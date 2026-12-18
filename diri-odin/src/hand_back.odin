package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// Going back to Diri 1.0: what Odin leaves for it, in ~/.diri-odin/hand-back.json.
//
// 1.0's own files stay 1.0's: from 0.12 on its Engine reads this one at boot and takes in what is
// new (diri-engine/src/hand_back.rs has the other side). One entry per session Odin started or ran,
// enough to list it and resume its conversation, and which of 1.0's schedules the person turned off
// here; 1.0 turns the others Odin took back on by the mark Odin left on them.
//
// Written by the build that replaced 1.0, each time its daemon stops, and by `--hand-back`, which
// the way back runs after the daemon is gone (scripts/go-back-to-diri-1.sh). Both read the saved
// files, so a daemon that crashed is no different.
//
//   Id          "odin-<session id>", the same every time, so a second trip updates the same record
//   From        the 1.0 session this one carries on
//   Left out    sessions on other machines, chats that never reached an agent, notes and browser
//               panes, and 1.0's own sessions that were never opened here (1.0 still has those)
//
// Coming to Odin again, 1.0 lists these sessions under those ids: d1_back_row below finds the row
// that is already here, so none shows twice.

HAND_BACK_VERSION :: 1
HAND_BACK_PREFIX :: "odin-"
HAND_BACK_LEDGER :: "diri2-hand-back.json" // 1.0's note of what it took in, in its folder

@(private = "file")
Hb_Session :: struct {
	id, from, kind, cwd, project, title, conversation, parent: string,
	created, updated: i64, // Unix seconds
	named, pinned, archived: bool,
}

@(private = "file")
Hb :: struct {
	list:  [dynamic]Hb_Session,
	seen:  map[string]bool, // ids
	convs: map[string]bool, // "<kind> <conversation>"
	rows:  D1_Rows,
	view:  json.Object, // ui-state.json's threads
}

hand_back_path :: proc(dir: string) -> string {return fmt.tprintf("%s/hand-back.json", dir)}

// 1.0's name for an agent.
diri1_agent_id :: proc(k: Tui_Agent_Kind) -> string {
	switch k {
	case .Shell:       return "shell"
	case .Claude:      return "claude-code"
	case .Codex:       return "codex"
	case .Pi:          return "pi"
	case .Gemini:      return "gemini"
	case .OpenCode:    return "opencode"
	case .Cursor:      return "cursor"
	case .Amp:         return "amp"
	case .Antigravity: return "antigravity"
	case .Aider:       return "aider"
	case .Cline:       return "cline"
	case .Copilot:     return "copilot"
	case .Devin:       return "devin"
	case .Droid:       return "droid"
	case .Grok:        return "grok"
	case .Hermes:      return "hermes"
	case .Kilo:        return "kilo"
	case .Kimi:        return "kimi"
	case .Kiro:        return "kiro"
	case .Maki:        return "maki"
	case .Qoder:       return "qoder"
	case .Generic:     return "generic"
	}
	return "shell"
}

@(private = "file")
hb_json :: proc(path: string) -> json.Object {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return nil
	v, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return nil
	o, _ := v.(json.Object)
	return o
}

// The id a session has in 1.0: its own there, or the one it gets.
@(private = "file")
hb_id :: proc(b: ^Hb, id: string) -> string {
	if h, ok := d1_hash_of_term(id); ok {
		if r := d1_row_find(&b.rows, h); r != nil do return r.sid
	}
	return len(id) > 0 ? fmt.tprintf("%s%s", HAND_BACK_PREFIX, id) : ""
}

@(private = "file")
hb_add :: proc(b: ^Hb, own_id: string, s_in: Hb_Session) {
	s := s_in
	if s.kind == "generic" do return // a command, not a conversation: 1.0 could only open a shell
	if !path_abs(s.cwd) do return
	if h, ok := d1_hash_of_term(own_id); ok {
		if r := d1_row_find(&b.rows, h); r != nil {
			if len(r.host) > 0 || len(r.launch.bad_host) > 0 do return // it stayed 1.0's, on its machine
			s.from = r.sid
			s.pinned = r.pinned
			s.named &&= r.title != r.was_title
		}
	}
	s.id = fmt.tprintf("%s%s", HAND_BACK_PREFIX, own_id)
	if strings.has_prefix(s.from, HAND_BACK_PREFIX) do s.id = s.from
	if !d1h_sid_ok(s.id) || b.seen[s.id] do return
	if len(s.conversation) > 0 {
		if !diri1_is_safe_resume_id(s.conversation, true) do return
		key := fmt.tprintf("%s %s", s.kind, s.conversation)
		if b.convs[key] do return // the same conversation in two rows is one session
		b.convs[key] = true
	}
	if s.project == s.cwd || (len(s.project) > 0 && !path_abs(s.project)) do s.project = ""
	s.parent = hb_id(b, s.parent)
	if e, ok := b.view[own_id].(json.Object); ok && json_obj_i64(e, "settled_at", 0) > 0 do s.archived = true
	b.seen[s.id] = true
	append(&b.list, s)
}

@(private = "file")
hb_terminals :: proc(b: ^Hb, dir: string) {
	closed := make(map[string]bool, allocator = context.temp_allocator)
	index := hb_json(fmt.tprintf("%s/terms/index.json", dir))
	terms, _ := index["terms"].(json.Array)
	for e in terms {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if json_obj_bool(o, "closed", false) {
			closed[id] = true
			continue
		}
		conv := json_obj_str(o, "resume", "")
		if json_obj_bool(o, "ended", false) && len(conv) == 0 do continue
		mo: json.Object
		if mv, err := json.parse(transmute([]u8)json_obj_str(o, "meta", ""), allocator = context.temp_allocator); err == .None do mo, _ = mv.(json.Object)
		created := json_obj_i64(o, "created", 0)
		hb_add(b, id, Hb_Session{
			kind = diri1_agent_id(dterm_agent_from_name(json_obj_str(o, "agent", "Shell"))),
			cwd = json_obj_str(o, "cwd", json_obj_str(o, "launch_cwd", "")),
			project = json_obj_str(mo, "project", ""),
			title = json_obj_str(mo, "title", ""),
			named = json_obj_bool(mo, "named", false),
			conversation = conv,
			parent = json_obj_str(o, "parent", ""),
			created = created,
			updated = max(json_obj_i64(o, "active_at", 0), json_obj_i64(mo, "ts", 0), created),
		})
	}
	// Rows whose terminal the daemon no longer has: what the window last showed. The layout nests
	// them in several lists, so every {"k":"term"} in it counts.
	walk :: proc(b: ^Hb, v: json.Value, closed: map[string]bool) {
		#partial switch x in v {
		case json.Array:
			for e in x do walk(b, e, closed)
		case json.Object:
			if json_obj_str(x, "k", "") != "term" {
				for _, e in x do walk(b, e, closed)
				return
			}
			id := json_obj_str(x, "dt", json_obj_str(x, "row", ""))
			conv := json_obj_str(x, "resume", "")
			if !term_row_is_dterm_id(id) || len(conv) == 0 || closed[id] do return
			if h, ok := d1_hash_of_term(id); ok {
				if r := d1_row_find(&b.rows, h); r != nil && !r.opened do return
			}
			ts := json_obj_i64(x, "ts", 0)
			hb_add(b, id, Hb_Session{
				kind = diri1_agent_id(dterm_agent_from_name(json_obj_str(x, "agent", "Shell"))),
				cwd = json_obj_str(x, "cwd", ""), project = json_obj_str(x, "project", ""),
				title = json_obj_str(x, "title", ""), named = json_obj_bool(x, "named", false),
				conversation = conv, created = ts, updated = ts,
			})
		}
	}
	layout, _ := store_read(.Layout, fmt.tprintf("%s/layout.json", dir))
	walk(b, layout, closed)
	// 1.0's own sessions that ran here and whose terminal ended.
	for &r in b.rows.rows {
		if !r.opened || r.closed || r.taken || len(r.resume) == 0 do continue
		hb_add(b, strings.clone(d1_term_id(r.h), context.temp_allocator), Hb_Session{
			kind = diri1_agent_id(r.agent), cwd = r.cwd, project = r.project, title = r.title,
			named = r.titled, conversation = r.resume, created = r.ts, updated = r.ts,
		})
	}
}

// The agent and conversation a chat continues with.
@(private = "file")
hb_chat_conversation :: proc(th: ^Store_Thread) -> (kind, conv: string) {
	acp, acp_ok := diri1_map_agent_kind(strings.trim_prefix(th.acp_agent, "acp:"))
	if p, answered := th.last_provider.?; answered {
		switch p {
		case .Claude: if len(th.claude_sid) > 0 do return "claude-code", th.claude_sid
		case .Codex:  if len(th.codex_sid) > 0 do return "codex", th.codex_sid
		case .Gemini: if len(th.gemini_sid) > 0 do return "gemini", th.gemini_sid
		case .Grok:
			if len(th.grok_sid) > 0 do return "cursor", th.grok_sid
			if len(th.acp_sid) > 0 do return "cursor", th.acp_sid
		case .Acp:    if len(th.acp_sid) > 0 && acp_ok do return diri1_agent_id(acp), th.acp_sid
		}
	}
	if len(th.claude_sid) > 0 do return "claude-code", th.claude_sid
	if len(th.codex_sid) > 0 do return "codex", th.codex_sid
	if len(th.gemini_sid) > 0 do return "gemini", th.gemini_sid
	if len(th.grok_sid) > 0 do return "cursor", th.grok_sid
	if len(th.acp_sid) > 0 && acp_ok do return diri1_agent_id(acp), th.acp_sid
	return
}

@(private = "file")
hb_chats :: proc(b: ^Hb, st: ^Store_State) {
	for &th in st.threads {
		if len(th.host) > 0 do continue
		kind, conv := hb_chat_conversation(&th)
		if len(conv) == 0 do continue
		project := th.group_idx >= 0 && th.group_idx < len(st.groups) ? st.groups[th.group_idx].path : ""
		created := th.updated_at
		if len(th.messages) > 0 && th.messages[0].started_at > 0 do created = min(created, th.messages[0].started_at)
		hb_add(b, th.id, Hb_Session{
			kind = kind, conversation = conv, cwd = len(th.cwd) > 0 ? th.cwd : project, project = project,
			title = th.title, named = th.named, parent = th.parent_id,
			created = created, updated = th.updated_at,
			pinned = th.pinned, archived = th.archived || th.closed_bg,
		})
	}
}

// 1.0's schedules that are Odin's now and that the person turned off or deleted here.
@(private = "file")
hb_schedules_off :: proc(e: ^Sched_Engine, d1_dir: string) -> []string {
	off := make([dynamic]string, context.temp_allocator)
	for &s in d1_sched_read_db(fmt.tprintf("%s/%s", d1_dir, D1_SCHED_DB), context.temp_allocator) {
		if s.enabled || s.taken_ms <= 0 do continue
		id := d1_odin_id(s.id)
		i := sched_find(e, id)
		if sched_d1_gone(e, id) || (i >= 0 && e.list[i].paused && !d1_note_waiting(e.list[i].note)) do append(&off, s.id)
	}
	return off[:]
}

hand_back_json :: proc(dir: string, st: ^Store_State, off: []string, now_ms: i64) -> (body: string, count: int) {
	b: Hb
	b.list.allocator = context.temp_allocator
	b.seen = make(map[string]bool, allocator = context.temp_allocator)
	b.convs = make(map[string]bool, allocator = context.temp_allocator)
	if root, _ := store_read(.Diri1_Rows, fmt.tprintf("%s/diri1_rows.json", dir)); root != nil do _ = d1_rows_from_json(&b.rows, root)
	defer d1_rows_destroy(&b.rows)
	ui, _ := store_read(.Ui_State, fmt.tprintf("%s/ui-state.json", dir))
	b.view, _ = ui["threads"].(json.Object)
	hb_terminals(&b, dir)
	hb_chats(&b, st)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"id":"%s","writtenAt":%d,"sessions":[`, HAND_BACK_VERSION, dterm_new_uuid(context.temp_allocator), now_ms)
	kv :: proc(sb: ^strings.Builder, k, v: string) {
		if len(v) == 0 do return
		fmt.sbprintf(sb, `,"%s":`, k)
		json_write_str(sb, v)
	}
	for &s, i in b.list {
		strings.write_string(&sb, i > 0 ? ",\n{\"id\":" : "\n{\"id\":")
		json_write_str(&sb, s.id)
		kv(&sb, "from", s.from)
		kv(&sb, "kind", s.kind)
		kv(&sb, "cwd", s.cwd)
		kv(&sb, "project", s.project)
		kv(&sb, "title", s.title)
		kv(&sb, "conversation", s.conversation)
		kv(&sb, "parent", s.parent)
		fmt.sbprintf(&sb, `,"createdAt":%d,"updatedAt":%d`, s.created * 1000, s.updated * 1000)
		if s.named do strings.write_string(&sb, `,"named":true`)
		if s.pinned do strings.write_string(&sb, `,"pinned":true`)
		if s.archived do strings.write_string(&sb, `,"archived":true`)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "\n],\"schedulesOff\":[")
	for id, i in off {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, id)
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb), len(b.list)
}

hand_back_write :: proc(dir: string, st: ^Store_State, e: ^Sched_Engine, d1_dir: string) -> (count: int, ok: bool) {
	body, n := hand_back_json(dir, st, hb_schedules_off(e, d1_dir), diri_now_unix() * 1000)
	path := strings.clone_to_cstring(hand_back_path(dir), context.temp_allocator)
	return n, diri_atomic_write_file(path, raw_data(body), i32(len(body))) == 0
}

// The daemon is leaving and its terminals are saved. Only the build that took 1.0's place.
hand_back_daemon :: proc(d: ^Daemon) {
	when ODIN_TEST do return
	app := bundle_of_path(daemon_self_exe())
	if len(app) == 0 || bundle_string(app, "CFBundleIdentifier") != CUTOVER_BUNDLE_ID do return
	dir := diri_data_dir(context.temp_allocator)
	if d.state_path != fmt.tprintf("%s/state.json", dir) do return
	n, ok := hand_back_write(dir, &d.state, &d.schedules, d1m_dir())
	dlog(ok ? "left %d sessions for Diri 1.0" : "couldn't write %d sessions for Diri 1.0", n)
}

// --hand-back: the same from the saved files, once the daemon is gone.
hand_back_main :: proc(sock_path, state_path: string) -> int {
	if fd := diri_uds_connect(strings.clone_to_cstring(sock_path, context.temp_allocator)); fd >= 0 {
		diri_fd_close(fd)
		fmt.eprintln("Diri is still running.")
		return 2
	}
	d: Daemon
	d.listen_fd = -1
	d.state_path = state_path
	store_state_init(&d.state)
	if os.exists(state_path) && !store_state_load(state_path, &d.state) {
		fmt.eprintln("Diri's sessions couldn't be read.")
		return 1
	}
	_ = journal_daemon_boot(&d) // a daemon that crashed: what it hadn't saved
	daemon_sched_boot(&d)
	n, ok := hand_back_write(diri_data_dir(context.temp_allocator), &d.state, &d.schedules, d1m_dir())
	if !ok {
		fmt.eprintln("The list of sessions couldn't be written.")
		return 1
	}
	fmt.printfln("%d", n)
	return 0
}

// ── Coming to Odin again ────────────────────────────────────────────────────

@(private = "file")
Hb_Returned :: struct {id, sid, conversation: string}
@(private = "file")
g_hb_returned: [dynamic]Hb_Returned

// Daemon boot, before it runs anything. When 1.0 took in the last hand-back, what it did since is
// newer than what is saved here. Once per trip: the next hand-back is written when this daemon stops.
hand_back_return :: proc(d: ^Daemon, dir, d1_dir: string) {
	hb := hb_json(hand_back_path(dir))
	id := json_obj_str(hb, "id", "")
	taken := len(id) > 0 && id == json_obj_str(hb_json(fmt.tprintf("%s/%s", d1_dir, HAND_BACK_LEDGER)), "lastId", "")
	hand_back_schedules_return(d, d1_dir, taken)
	if !taken do return
	hand_back_sessions_return(hb, d1_dir)
	_ = posix.unlink(strings.clone_to_cstring(hand_back_path(dir), context.temp_allocator))
}

// A conversation that moved on in 1.0 (/clear there starts another): the terminal here continues
// with that one. And the terminal learns its 1.0 id, so one still running there is shown, not
// started a second time (d1_holder.odin).
@(private = "file")
hand_back_sessions_return :: proc(hb: json.Object, d1_dir: string) {
	root, found, _ := d1_state_read(d1_dir)
	if !found do return
	theirs := make(map[string]string, allocator = context.temp_allocator)
	list, _ := root["sessions"].(json.Array)
	for e in list {
		o := e.(json.Object) or_continue
		theirs[json_obj_str(o, "id", "")] = json_obj_str(o, "agentSessionID", "")
	}
	given, _ := hb["sessions"].(json.Array)
	for e in given {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		sid := json_obj_str(o, "from", "")
		conv, has := theirs[sid]
		if !has do conv, has = theirs[id]
		if !has do continue
		if !(sid in theirs) do sid = id
		if conv == json_obj_str(o, "conversation", "") do conv = ""
		own := strings.trim_prefix(id, HAND_BACK_PREFIX)
		if strings.has_prefix(sid, HAND_BACK_PREFIX) && !term_row_is_dterm_id(own) do own = strings.clone(d1_term_id(d1_sid_hash(sid)), context.temp_allocator) // a chat that became a terminal
		append(&g_hb_returned, Hb_Returned{strings.clone(own), strings.clone(sid), strings.clone(conv)})
	}
}

// dt_load_index: terminal `id` as 1.0 left it.
hand_back_returned :: proc(id: string, resume, d1_sid: ^string) {
	for &r in g_hb_returned do if r.id == id {
		if len(r.conversation) > 0 && diri1_is_safe_resume_id(r.conversation, true) {
			delete(resume^)
			resume^ = strings.clone(r.conversation)
		}
		if len(d1_sid^) == 0 && d1h_sid_ok(r.sid) {
			delete(d1_sid^)
			d1_sid^ = strings.clone(r.sid)
		}
		return
	}
}

// 1.0 had its schedules back, so the copies here stop until they are taken over again
// (diri1_takeover.odin), counting from what ran there. One turned off or deleted in 1.0 stays off.
hand_back_schedules_return :: proc(d: ^Daemon, d1_dir: string, taken: bool) {
	e := &d.schedules
	list := d1_sched_read_db(fmt.tprintf("%s/%s", d1_dir, D1_SCHED_DB), context.temp_allocator)
	for &s in e.list {
		if !s.d1_taken || s.paused do continue
		their: ^D1_Sched
		for &t in list do if d1_odin_id(t.id) == s.id do their = &t
		on := their != nil && their.enabled
		if their != nil && !on && their.taken_ms > 0 do continue // still Odin's
		if !on && !taken do continue
		s.paused = true
		delete(s.note)
		s.note = strings.clone(on ? D1_NOTE_RUNNING : "")
		sched_journal_schedule(e, &s)
		e.dirty = true
	}
	if e.dirty do sched_recompute(e)
}

// The session here that 1.0's record `sid` was made from: its row or its chat. "" = it isn't one,
// or it is gone from here.
hand_back_row :: proc(app: ^App_State, sid: string) -> (row: string, chat: bool) {
	if !strings.has_prefix(sid, HAND_BACK_PREFIX) do return
	id := sid[len(HAND_BACK_PREFIX):]
	if app.client.has_state do for &th in app.client.state.threads do if th.id == id do return th.id, true
	if i := find_agent_idx_by_id(app, id); i >= 0 do return agent_id(&app.agents[i]), false
	return
}
