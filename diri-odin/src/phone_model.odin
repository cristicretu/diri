package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// The session list the phone shows: every chat, terminal, session on a host and note, in the Mac
// sidebar's order. Chats come from the daemon's state, terminals from phone_term.odin, and what only
// the app knows (settled, snoozed, seen, sessions on hosts, notes) from the files the app writes,
// so the list is the same with the app quit.

Phone_Note_Row :: struct {
	id, title, project, parent: string,
	created, updated:           i64,
}

Phone_Files :: struct {
	mu:       sync.Mutex,
	stamp:    u64,
	loaded:   bool,
	arena:    mem.Dynamic_Arena,
	views:    map[string]Ui_Thread_View, // by row id
	ui_mtime: i64,
	remotes:  []Remote_Record,
	hosts:    []Remote_Host_Entry,
	notes:    []Phone_Note_Row,
	d1:       D1_Rows, // sessions from Diri 1.0 (phone_d1.odin)
	styles:   map[string]string, // project root -> the tile picked for it, as JSON (phone_icons.odin)
	spaces:   Phone_Spaces, // phone_spaces.odin
}

@(private = "file")
g_files: Phone_Files
g_phone_data_dir: string // tests

phone_data_dir :: proc(allocator := context.temp_allocator) -> string {
	if len(g_phone_data_dir) > 0 do return strings.clone(g_phone_data_dir, allocator)
	return diri_data_dir(allocator)
}

phone_notes_dir :: proc(allocator := context.temp_allocator) -> string {
	return strings.concatenate({phone_data_dir(context.temp_allocator), "/notes"}, allocator)
}

@(private = "file")
stat_stamp :: proc(path: string) -> (stamp: u64, mtime: i64) {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return 0, 0
	ns := time.to_unix_nanoseconds(fi.modification_time)
	return u64(ns) ~ (u64(fi.size) << 40) ~ 1, ns / 1_000_000_000
}

// Only the desktop app refreshes the catalog. Check its file on the daemon
// thread so a selection is validated against the same list the phone saw.
phone_refresh_models :: proc(d: ^Daemon) {
	when ODIN_TEST {
		if len(g_phone_data_dir) == 0 do return
	}
	dir := phone_data_dir()
	stamp, _ := stat_stamp(models_cache_path(dir))
	if stamp == 0 || stamp == d.models_stamp do return
	// The app saves the ACP rows too. Don't scan the executable paths on the daemon loop.
	if models_reload_cache(dir, probe_acp = false) do d.models_stamp = stamp
}

@(private = "file")
files_stamp :: proc() -> u64 {
	dir := phone_data_dir()
	h := u64(1)
	for name in ([?]string{"ui-state.json", "remote-sessions.json", "hosts.json", "notes", "notes/.closed", "diri1_rows.json", "project-style.json", "spaces.json", "themes.json", "plugins/lock.json"}) {
		s, _ := stat_stamp(fmt.tprintf("%s/%s", dir, name))
		h = h * 1099511628211 ~ s
	}
	return h
}

phone_files_stale :: proc() -> bool {
	s := files_stamp()
	sync.mutex_guard(&g_files.mu)
	return !g_files.loaded || g_files.stamp != s
}

// Locks and returns the files' facts, read again when one changed. Unlock with phone_files_done.
phone_files :: proc() -> ^Phone_Files {
	f := &g_files
	s := files_stamp()
	sync.mutex_lock(&f.mu)
	if f.loaded && f.stamp == s do return f
	if !f.loaded do mem.dynamic_arena_init(&f.arena)
	else do mem.dynamic_arena_free_all(&f.arena)
	f.loaded, f.stamp = true, s
	al := mem.dynamic_arena_allocator(&f.arena)
	dir := phone_data_dir()
	f.views = make(map[string]Ui_Thread_View, 64, al)
	f.remotes, f.hosts, f.notes = nil, nil, nil
	ui := fmt.tprintf("%s/ui-state.json", dir)
	_, f.ui_mtime = stat_stamp(ui)
	if root, _ := store_read(.Ui_State, ui); root != nil do read_views(f, root, al)
	if root, _ := store_read(.Remote_Sessions, fmt.tprintf("%s/remote-sessions.json", dir)); root != nil do f.remotes = remote_sessions_from_json(root, al)[:]
	if root, _ := store_read(.Hosts, fmt.tprintf("%s/hosts.json", dir)); root != nil do f.hosts = remote_hosts_from_json(root, al)[:]
	read_notes(f, al)
	f.styles = phone_styles_read(dir, al)
	f.spaces = phone_spaces_read(dir, al)
	phone_d1_load(&f.d1, dir, al)
	return f
}

phone_files_done :: proc(f: ^Phone_Files) {
	sync.mutex_unlock(&f.mu)
}

phone_files_reset :: proc() {
	sync.mutex_guard(&g_files.mu)
	if g_files.loaded do mem.dynamic_arena_destroy(&g_files.arena)
	g_files.loaded, g_files.stamp = false, 0
	g_files.views, g_files.remotes, g_files.hosts, g_files.notes = nil, nil, nil, nil
	g_files.d1, g_files.styles, g_files.spaces = {}, nil, {}
}

@(private = "file")
read_views :: proc(f: ^Phone_Files, root: json.Object, al: mem.Allocator) {
	threads, _ := root["threads"].(json.Object)
	for id, ev in threads do if eo, ok := ev.(json.Object); ok do f.views[strings.clone(id, al)] = ui_thread_view_from_json(eo)
}

@(private = "file")
read_notes :: proc(f: ^Phone_Files, al: mem.Allocator) {
	dir := phone_notes_dir()
	closed := ""
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/.closed", dir), context.temp_allocator); err == nil do closed = string(data)
	shut := make(map[string]bool, 16, context.temp_allocator)
	for line in strings.split_lines_iterator(&closed) do if len(line) > 0 do shut[strings.trim_space(line)] = true
	ents, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	out := make([dynamic]Phone_Note_Row, 0, len(ents), al)
	for e in ents {
		if e.type != .Regular || !strings.has_suffix(e.name, ".json") do continue
		id := strings.trim_suffix(e.name, ".json")
		if !note_is_safe_id(id) || shut[id] do continue
		doc: Note_Doc
		defer note_doc_destroy(&doc)
		if !note_doc_load(id, &doc, dir) || doc.id != id || note_doc_is_blank(&doc) do continue
		append(&out, Phone_Note_Row{
			id = strings.clone(id, al), title = strings.clone(phone_note_title(doc.title), al),
			project = strings.clone(doc.project_path, al), parent = strings.clone(doc.parent, al), created = doc.created_at, updated = doc.updated_at,
		})
	}
	f.notes = out[:]
}

phone_note_title :: proc(t: string) -> string {
	return note_title_is_default(t) ? "Untitled" : strings.trim_space(t)
}

phone_remote_record :: proc(sid: string, allocator := context.temp_allocator) -> (Remote_Record, bool) {
	f := phone_files()
	defer phone_files_done(f)
	for r in f.remotes do if r.sid == sid {
		o := r
		o.sid, o.host = strings.clone(r.sid, allocator), strings.clone(r.host, allocator)
		o.cwd, o.project = strings.clone(r.cwd, allocator), strings.clone(r.project, allocator)
		o.title, o.parent = strings.clone(r.title, allocator), strings.clone(r.parent, allocator)
		o.d1 = strings.clone(r.d1, allocator)
		return o, true
	}
	return phone_d1_remote_record(f, sid, allocator)
}

// ── Names on the wire ────────────────────────────────────────────────────────

// Terminal agents under 1.0's manifest ids.
phone_kind_id :: proc(k: Tui_Agent_Kind) -> string {
	#partial switch k {
	case .Claude: return "claude-code"
	case .Generic: return "generic"
	}
	return strings.to_lower(fmt.tprint(k), context.temp_allocator)
}

phone_kind_from_id :: proc(id: string) -> (Tui_Agent_Kind, bool) {
	for k in Tui_Agent_Kind do if k != .Generic && phone_kind_id(k) == id do return k, true
	return .Shell, false
}

phone_write_kind :: proc(sb: ^strings.Builder, id: string) {
	switch id {
	case "claude-code": strings.write_string(sb, `{"claudeCode":{}}`)
	case "codex", "cursor", "gemini", "shell": fmt.sbprintf(sb, `{{"%s":{{}}}}`, id)
	case:
		strings.write_string(sb, `{"agent":{"id":`)
		phone_json_str(sb, id)
		strings.write_string(sb, "}}")
	}
}

phone_chat_kind :: proc(th: ^Store_Thread) -> string {
	switch model_spec_by_id(th.model_id).provider {
	case .Claude: return "claude-code"
	case .Codex: return "codex"
	case .Gemini: return "gemini"
	case .Grok: return "cursor"
	case .Acp:
		if len(th.acp_agent) > 0 do return strings.trim_prefix(th.acp_agent, "acp:")
		return strings.trim_prefix(th.model_id, "acp:")
	}
	return "claude-code"
}

PHONE_NO_PROJECT :: "none"

phone_group_id :: proc(g: ^Store_Group) -> string {
	return len(g.path) > 0 ? strings.trim_right(g.path, "/") : g.name
}

// ── Rows ─────────────────────────────────────────────────────────────────────

Phone_Row :: struct {
	id, json: string,
	sort:     i64,
	hash:     u64,
	snoozed:  bool,
	settled:  bool,
	changed:  bool, // scratch for /api/events
}

Phone_List :: struct {
	rows:     [dynamic]Phone_Row,
	projects: string, // JSON array
	order:    string, // JSON array of project ids
	spaces:   string, // JSON array (phone_spaces.odin), "" without any
	implicit_space: string, // identity only, no switcher
	files:    ^Phone_Files,
	al:       mem.Allocator,
	only:     string, // build just this chat
	have:     map[string]bool, // ids and conversations listed so far
	ps:       strings.Builder, // the projects while they are listed; `projects` once closed
	listed:   map[string]bool, // project ids in `ps`
	unlisted: map[string]string, // rows' projects that are no Mac project: id -> host ("" = this Mac)
}

@(private = "file")
kv_str :: proc(sb: ^strings.Builder, key, val: string) {
	fmt.sbprintf(sb, `,"%s":`, key)
	phone_json_str(sb, val)
}

@(private = "file")
row_head :: proc(sb: ^strings.Builder, id, kind, cwd, project, title, surface: string) {
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, id)
	strings.write_string(sb, `,"kind":`)
	phone_write_kind(sb, kind)
	kv_str(sb, "cwd", cwd)
	kv_str(sb, "projectID", len(project) > 0 ? project : PHONE_NO_PROJECT)
	kv_str(sb, "title", title)
	fmt.sbprintf(sb, `,"surface":"%s"`, surface)
}

@(private = "file")
row_times :: proc(sb: ^strings.Builder, created, updated, seen: i64, pinned: bool, settled_at: i64) {
	fmt.sbprintf(sb, `,"createdAt":%d,"updatedAt":%d,"pinned":%v,"settled":%v`, created * 1000, updated * 1000, pinned, settled_at > 0)
	if seen > 0 do fmt.sbprintf(sb, `,"lastSeenAt":%d`, seen * 1000)
	if settled_at > 0 do fmt.sbprintf(sb, `,"archivedAt":%d`, settled_at * 1000) // the shipped app shelves these
}

phone_row_str :: proc(sb: ^strings.Builder, key, val: string) {kv_str(sb, key, val)}
phone_row_head :: proc(sb: ^strings.Builder, id, kind, cwd, project, title, surface: string) {row_head(sb, id, kind, cwd, project, title, surface)}
phone_row_times :: proc(sb: ^strings.Builder, created, updated, seen: i64, pinned: bool, settled_at: i64) {row_times(sb, created, updated, seen, pinned, settled_at)}

// The session this one was started from. The shipped app leaves a shell with a "parent" out of its
// list (in 1.0 that was a pane inside the agent's tab), so a shell's goes under "parentID" only.
phone_row_parent :: proc(sb: ^strings.Builder, parent: string, shell: bool) {
	if len(parent) == 0 do return
	if !shell do kv_str(sb, "parent", parent)
	kv_str(sb, "parentID", parent)
}

@(private = "file")
row_git :: proc(sb: ^strings.Builder, cwd: string) {
	if len(cwd) == 0 do return
	if strings.contains(cwd, "/worktrees/") do kv_str(sb, "worktreePath", cwd)
	if br := phone_git_branch(cwd); len(br) > 0 do kv_str(sb, "gitBranch", br)
}

// Read from the files, no git: "" when detached or not a repository.
phone_git_branch :: proc(cwd: string) -> string {
	gd, _, ok := checkout_resolve_git_dirs(cwd)
	if !ok do return ""
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/HEAD", gd), context.temp_allocator)
	if err != nil do return ""
	s := strings.trim_space(string(data))
	return strings.has_prefix(s, "ref: refs/heads/") ? s[len("ref: refs/heads/"):] : ""
}

// Plain text for a one-line preview: markdown marks and line breaks go.
phone_preview :: proc(text: string, n: int) -> string {
	sb := strings.builder_make(context.temp_allocator)
	space := false
	for r in text {
		if strings.builder_len(sb) > n * 4 do break
		switch r {
		case '\n', '\r', '\t', ' ': space = strings.builder_len(sb) > 0
		case '*', '`', '#':
		case:
			if space do strings.write_byte(&sb, ' ')
			space = false
			strings.write_rune(&sb, r)
		}
	}
	return phone_clip_runes(strings.to_string(sb), n)
}

phone_clip_runes :: proc(s: string, n: int) -> string {
	k := 0
	for _, i in s {
		if k == n do return strings.concatenate({s[:i], "…"}, context.temp_allocator)
		k += 1
	}
	return s
}

phone_turn_number :: proc(th: ^Store_Thread) -> int {
	n := 0
	for &m in th.messages do if !m.from_user do n += 1
	return n
}

phone_write_ask :: proc(sb: ^strings.Builder, p: ^Pending_Ask) {
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, p.id)
	strings.write_string(sb, `,"questions":[`)
	for &q, i in p.questions {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"header":`)
		phone_json_str(sb, q.header)
		kv_str(sb, "question", q.question)
		fmt.sbprintf(sb, `,"multiSelect":%v,"options":[`, q.multi_select)
		for &o, j in q.options {
			if j > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"label":`)
			phone_json_str(sb, o.label)
			kv_str(sb, "description", o.description)
			strings.write_byte(sb, '}')
		}
		strings.write_string(sb, "]}")
	}
	strings.write_string(sb, "]}")
}

// What the buttons on the phone answer, in the order the digits 1, 2, 3 pick them.
phone_approval_options :: proc(a: ^Tool_Approval) -> []string {
	out := make([dynamic]string, 0, 3, context.temp_allocator)
	append(&out, "Allow")
	if len(a.rule_label) > 0 do append(&out, a.rule_label)
	append(&out, "Deny")
	return out[:]
}

phone_approval_risk :: proc(a: ^Tool_Approval) -> string {
	if a.tool == "Bash" do return approval_command_is_destructive(a.detail) ? "destructive" : "neutral"
	if approval_is_edit_tool(a.tool) do return "fileWrite"
	if strings.has_prefix(a.tool, "Web") do return "network"
	return "neutral"
}

@(private = "file")
write_options :: proc(sb: ^strings.Builder, opts: []string) {
	strings.write_byte(sb, '[')
	for o, i in opts {
		if i > 0 do strings.write_byte(sb, ',')
		phone_json_str(sb, o)
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
chat_needs :: proc(sb: ^strings.Builder, th: ^Store_Thread) -> bool {
	if len(th.tool_approvals) > 0 {
		a := &th.tool_approvals[0]
		strings.write_string(sb, `,"status":{"needsInput":{"_0":"permission"}},"needsInput":{"kind":"permission","summary":`)
		phone_json_str(sb, a.title)
		if len(a.detail) > 0 do kv_str(sb, "promptExcerpt", fmt.tprintf("%s\n%s", a.title, phone_clip(a.detail, 1000)))
		strings.write_string(sb, `,"options":`)
		write_options(sb, phone_approval_options(a))
		fmt.sbprintf(sb, `,"riskHint":"%s","occurredAt":%d}`, phone_approval_risk(a), a.created_at * 1000)
		strings.write_string(sb, `,"approval":{"id":`)
		phone_json_str(sb, a.id)
		kv_str(sb, "title", a.title)
		kv_str(sb, "detail", phone_clip(a.detail, 8000))
		kv_str(sb, "reason", phone_clip(a.reason, 2000))
		kv_str(sb, "ruleLabel", a.rule_label)
		if len(a.preview) > 0 do kv_str(sb, "preview", phone_clip(a.preview, 8000))
		if len(a.preview_path) > 0 do kv_str(sb, "previewPath", a.preview_path)
		fmt.sbprintf(sb, `,"createdAt":%d},"approvalCount":%d`, a.created_at * 1000, len(th.tool_approvals))
		return true
	}
	if pending_ask_active(&th.pending_ask) {
		p := &th.pending_ask
		q := &p.questions[0]
		strings.write_string(sb, `,"status":{"needsInput":{"_0":"question"}},"needsInput":{"kind":"question","summary":`)
		phone_json_str(sb, q.question)
		strings.write_string(sb, `,"options":`)
		opts := make([dynamic]string, 0, len(q.options), context.temp_allocator)
		// Digits pick one answer to one question; anything longer is answered in the session.
		if len(p.questions) == 1 && !q.multi_select && len(q.options) <= 9 do for o in q.options do append(&opts, o.label)
		write_options(sb, opts[:])
		fmt.sbprintf(sb, `,"riskHint":"neutral","occurredAt":%d},"ask":`, th.updated_at * 1000)
		phone_write_ask(sb, p)
		return true
	}
	return false
}

@(private = "file")
list_chats :: proc(d: ^Daemon, l: ^Phone_List) {
	now := diri_now_unix()
	for &th in d.state.threads {
		if th.closed_bg || (len(l.only) > 0 && th.id != l.only) do continue
		if th.kind == .Other do continue
		view, known := l.files.views[th.id]
		send_at, run := sbg_thread_send_times(&th)
		busy := thread_working(&th) || len(th.queued) > 0
		failed := !busy && len(th.last_error) > 0
		asking := pending_ask_active(&th.pending_ask)
		st: Thread_Status = len(th.tool_approvals) > 0 ? .Pending_Approval : asking ? .Awaiting_Input : busy ? .Working : .Idle
		space_id := space_thread_id(&th)
		working := len(space_id) > 0 && view.settled_at > 0 && !busy ? view.settled_working : busy
		_ = sbg_step(&view, {status = st, working = working, failed_at = failed ? th.updated_at : 0, run_started = run}, now)
		settled := view.settled_at
		if settled == 0 && th.archived do settled = max(th.updated_at, 1)
		if len(space_id) > 0 {
			spaces := &l.files.spaces
			present := len(spaces.ids) == 0 && space_id == (len(spaces.implicit) > 0 ? spaces.implicit : SPACE_PERSONAL)
			for id in spaces.ids do present ||= id == space_id
			if !present do settled = max(th.updated_at, 1)
		}
		if st == .Pending_Approval || st == .Awaiting_Input do settled = 0 // a question is never shelved out of sight

		sb := strings.builder_make(l.al)
		gid := ""
		if th.group_idx >= 0 && th.group_idx < len(d.state.groups) do gid = phone_group_id(&d.state.groups[th.group_idx])
		row_head(&sb, th.id, phone_chat_kind(&th), len(th.host) > 0 && len(th.remote_cwd) > 0 ? th.remote_cwd : th.cwd, gid, th.title, "chat")
		if len(space_id) > 0 do kv_str(&sb, "spaceID", space_id)
		if len(th.host) > 0 do kv_str(&sb, "host", th.host)
		if store_find_thread(&d.state, th.parent_id) >= 0 || term_id_is_terminal(th.parent_id) || strings.has_prefix(th.parent_id, REMOTE_ID_PREFIX) do phone_row_parent(&sb, th.parent_id, false)
		for c in ([?]string{th.claude_sid, th.codex_sid, th.gemini_sid, th.grok_sid}) do if len(c) > 0 && len(l.only) == 0 do l.have[strings.clone(c, l.al)] = true
		spec := model_spec_by_id(th.model_id)
		strings.write_string(&sb, `,"model":{"id":`)
		phone_json_str(&sb, th.model_id)
		kv_str(&sb, "label", spec.label)
		// Default is said when a new chat would run at another level: the phone takes that one when nothing is.
		if eff := phone_effort(&th, spec); eff != .Default || phone_effort(nil, spec) != .Default do kv_str(&sb, "effort", effort_key(eff))
		if spec.provider == .Codex && len(th.speed) > 0 && th.speed != SPEED_UNSET do kv_str(&sb, "speed", th.speed)
		strings.write_byte(&sb, '}')
		kv_str(&sb, "permMode", perm_mode_wire(perm_mode_resolved(perm_mode_for_thread(&d.state, &th))))
		fmt.sbprintf(&sb, `,"steerOk":%v`, th.steer_ok)
		if side_chat_available(&th) do strings.write_string(&sb, `,"sideChat":true`)
		if th.queue_held do strings.write_string(&sb, `,"queueHeld":true`)
		if view.snoozed_until > now do fmt.sbprintf(&sb, `,"snoozedUntil":%d`, view.snoozed_until * 1000)
		if !chat_needs(&sb, &th) do strings.write_string(&sb, busy ? `,"status":{"working":{}}` : `,"status":{"idle":{}}`)
		#reverse for &m in th.messages do if !m.from_user && len(m.text) > 0 {
			kv_str(&sb, "preview", phone_preview(m.text == TURN_STOPPED_TEXT ? "Stopped" : m.text, 200))
			break
		}
		if busy {
			kv_str(&sb, "activity", phone_activity(&th))
			if run > 0 do fmt.sbprintf(&sb, `,"turnStartedAt":%d`, run * 1000)
		}
		if failed do kv_str(&sb, "error", phone_clip(th.last_error, 600))
		phone_row_pr(&sb, &th.pr)

		seen := th.updated_at
		done := !busy && len(th.messages) >= 2
		if done {
			if known || view.last_viewed_at > 0 {
				if view.forced_unread || th.updated_at > view.last_viewed_at do seen = min(view.last_viewed_at, th.updated_at - 1)
			} else if th.updated_at > l.files.ui_mtime do seen = 0 // finished since the app last ran
		}
		row_times(&sb, created_of(th.id, th.updated_at), th.updated_at, seen, th.pinned, settled)
		append(&l.rows, Phone_Row{
			id = strings.clone(th.id, l.al), json = strings.to_string(sb), // closed by the caller, with the git facts
			sort = send_at, snoozed = view.snoozed_until > 0, settled = settled > 0,
		})
	}
}

// "t-<unix>-<n>": the id says when the chat was made.
@(private = "file")
created_of :: proc(id: string, fallback: i64) -> i64 {
	if !strings.has_prefix(id, "t-") do return fallback
	rest := id[2:]
	if i := strings.index_byte(rest, '-'); i > 0 do if n, ok := phone_parse_uint(rest[:i], 1 << 40); ok && n > 1_000_000_000 {
		if n > 1_000_000_000_000 do n /= 1000
		return min(i64(n), fallback)
	}
	return fallback
}

// What the agent is doing, in the app's words.
phone_activity :: proc(th: ^Store_Thread) -> string {
	if len(th.messages) == 0 do return "Thinking"
	if !th.running do return "Working" // only its background work is left
	m := &th.messages[len(th.messages) - 1]
	if m.from_user do return "Thinking"
	buf := make([]u8, 256, context.temp_allocator)
	provider := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : th.model_id).provider
	_, label := activity_derive(provider, m.steps[:], m.text, len(m.text) > 0 ? .Text : len(m.steps) > 0 ? .Step : .None, .EN, buf)
	return phone_clip_runes(label, 120)
}

@(private = "file")
list_main :: proc(d: ^Daemon, l: ^Phone_List) {
	list_chats(d, l)
	if len(l.only) > 0 do return
	l.ps = strings.builder_make(l.al)
	po := strings.builder_make(l.al)
	strings.write_byte(&l.ps, '[')
	strings.write_byte(&po, '[')
	for &g, i in d.state.groups {
		if i > 0 do strings.write_byte(&po, ',')
		id := phone_group_id(&g)
		phone_list_project(l, id, g.name, g.path)
		phone_json_str(&po, id)
	}
	strings.write_byte(&po, ']')
	l.order = strings.to_string(po)
}

// One entry of the projects array, with its tile.
phone_list_project :: proc(l: ^Phone_List, id, name, root: string, host := "") {
	if l.listed == nil do l.listed = make(map[string]bool, 16, l.al)
	if len(l.listed) > 0 do strings.write_byte(&l.ps, ',')
	l.listed[strings.clone(id, l.al)] = true
	strings.write_string(&l.ps, `{"id":`)
	phone_json_str(&l.ps, id)
	kv_str(&l.ps, "name", name)
	kv_str(&l.ps, "root", root)
	if len(host) > 0 do kv_str(&l.ps, "host", host)
	else do phone_project_tile(&l.ps, l.files, root)
	strings.write_byte(&l.ps, '}')
}

// A row's project. Terminals, notes, sessions on hosts and Diri 1.0's rows can sit in a folder that is
// no project of the Mac's; the phone still needs its name, and its icon when it is on this Mac.
phone_list_saw_project :: proc(l: ^Phone_List, project, host: string) {
	if !path_abs(project) || project in l.listed do return
	if l.unlisted == nil do l.unlisted = make(map[string]string, 16, l.al)
	if project in l.unlisted do return
	l.unlisted[strings.clone(project, l.al)] = strings.clone(host, l.al)
}

// Closes the projects array: the rows' own folders, then "No project".
phone_list_close_projects :: proc(l: ^Phone_List) {
	extra := make([dynamic]string, 0, len(l.unlisted), context.temp_allocator)
	for id in l.unlisted do if id not_in l.listed do append(&extra, id)
	slice.sort(extra[:])
	roots := make([dynamic]string, 0, len(extra), context.temp_allocator)
	for id in extra {
		host := l.unlisted[id]
		phone_list_project(l, id, phone_path_base(id), id, host)
		if len(host) == 0 do append(&roots, id)
	}
	phone_list_project(l, PHONE_NO_PROJECT, "No project", "")
	strings.write_byte(&l.ps, ']')
	l.projects = strings.to_string(l.ps)
	phone_row_roots_set(roots[:])
}

phone_path_base :: proc(p: string) -> string {
	t := strings.trim_right(p, "/")
	i := strings.last_index_byte(t, '/')
	return i < 0 ? t : t[i + 1:]
}

// The folders the last list named that are no Mac project: the icon route serves those too, and nothing
// else of the phone's choosing.
@(private = "file")
g_row_roots_mu: sync.Mutex
@(private = "file")
g_row_roots: map[string]bool

phone_row_roots_set :: proc(roots: []string) {
	sync.mutex_guard(&g_row_roots_mu)
	for k in g_row_roots do delete(k)
	clear(&g_row_roots)
	for r in roots do g_row_roots[strings.clone(r)] = true
}

phone_row_root_known :: proc(root: string) -> bool {
	sync.mutex_guard(&g_row_roots_mu)
	return root in g_row_roots
}

// The rows, newest first as in the Mac's sidebar, snoozed ones after, settled ones last. `l.al` holds
// everything returned. `only` builds one chat's row.
phone_list_build :: proc(al: mem.Allocator, only := "") -> (l: Phone_List, ok: bool) {
	l.al, l.only = al, only
	l.rows = make([dynamic]Phone_Row, 0, 64, al)
	f := phone_files()
	defer phone_files_done(f)
	l.files = f
	l.have = make(map[string]bool, 64, al)
	if !phone_on_main(&l, list_main) do return l, false
	for &r in l.rows { // chats: the git facts come from disk, so they are added on this thread
		sb := strings.builder_make(al)
		strings.write_string(&sb, r.json)
		if v, err := json.parse(transmute([]u8)strings.concatenate({r.json, "}"}, context.temp_allocator), allocator = context.temp_allocator); err == .None {
			o, _ := v.(json.Object)
			if len(json_obj_str(o, "host", "")) == 0 do row_git(&sb, json_obj_str(o, "cwd", ""))
		}
		strings.write_byte(&sb, '}')
		r.json = strings.to_string(sb)
	}
	if len(only) == 0 {
		list_terms(&l)
		list_remotes(&l)
		phone_d1_list(&l, &l.have)
		list_notes(&l)
		phone_list_close_projects(&l)
		l.spaces = strings.clone(f.spaces.json, al)
		l.implicit_space = strings.clone(f.spaces.implicit_json, al)
	}
	for &r in l.rows do r.hash = hash.fnv64a(transmute([]u8)r.json)
	slice.stable_sort_by(l.rows[:], proc(a, b: Phone_Row) -> bool {
		if a.settled != b.settled do return !a.settled
		if a.snoozed != b.snoozed do return !a.snoozed
		return a.sort > b.sort
	})
	l.files = nil
	return l, true
}

@(private = "file")
project_or :: proc(p, cwd: string) -> string {
	return strings.trim_right(p, "/")
}

@(private = "file")
list_terms :: proc(l: ^Phone_List) {
	now := diri_now_unix()
	for id in phone_term_ended(l.al) do l.have[id] = true // closed for good: its 1.0 entry isn't offered again
	for t in phone_term_rows() {
		view := l.files.views[t.id]
		busy := t.status == .Working && t.agent != .Shell
		asking := t.status == .Needs_Attention && !t.ended
		_ = sbg_step(&view, {status = asking ? .Awaiting_Input : busy ? .Working : .Idle, working = busy}, now)
		sb := strings.builder_make(l.al)
		row_head(&sb, t.id, phone_kind_id(t.launch), t.cwd, project_or(t.project, t.cwd), t.title, "terminal")
		phone_list_saw_project(l, project_or(t.project, t.cwd), "")
		phone_row_parent(&sb, t.parent, t.launch == .Shell)
		l.have[strings.clone(t.id, l.al)] = true
		if len(t.resume) > 0 do l.have[strings.clone(t.resume, l.al)] = true
		if t.agent != t.launch && t.agent != .Shell {
			strings.write_string(&sb, `,"foregroundAgent":`)
			phone_write_kind(&sb, phone_kind_id(t.agent))
		}
		unseen := !t.seen && t.status == .Done && t.agent != .Shell
		switch {
		case t.ended: fmt.sbprintf(&sb, `,"status":{{"exited":{{"_0":{{"code":%d,"reason":"process"}}}}}}`, t.exit_code)
		case asking:
			k := t.question ? "question" : "permission"
			fmt.sbprintf(&sb, `,"status":{{"needsInput":{{"_0":"%s"}}}},"needsInput":{{"kind":"%s","summary":"%s","options":[],"riskHint":"neutral","occurredAt":%d}}`,
				k, k, t.question ? "Waiting for your answer" : "Waiting for your approval", t.updated * 1000)
		case busy: strings.write_string(&sb, `,"status":{"working":{}}`)
		case: strings.write_string(&sb, `,"status":{"idle":{}}`)
		}
		row_git(&sb, t.cwd)
		row_times(&sb, t.created, t.updated, unseen ? t.updated - 1 : t.updated, false, view.settled_at)
		strings.write_byte(&sb, '}')
		append(&l.rows, Phone_Row{id = strings.clone(t.id, l.al), json = strings.to_string(sb), sort = t.sort_ts, snoozed = view.snoozed_until > 0, settled = view.settled_at > 0})
	}
}

@(private = "file")
list_remotes :: proc(l: ^Phone_List) {
	now := diri_now_unix()
	for r in l.files.remotes {
		id := strings.concatenate({REMOTE_ID_PREFIX, r.sid}, l.al)
		view := l.files.views[id]
		_ = sbg_step(&view, {status = .Idle}, now)
		sb := strings.builder_make(l.al)
		row_head(&sb, id, phone_kind_id(r.agent), r.cwd, project_or(r.project, r.cwd), len(r.title) > 0 ? r.title : tui_agent_display_name(r.agent), "terminal")
		phone_list_saw_project(l, project_or(r.project, r.cwd), r.host)
		phone_row_parent(&sb, r.parent, r.agent == .Shell)
		l.have[id] = true
		kv_str(&sb, "host", r.host)
		strings.write_string(&sb, `,"status":{"idle":{}}`)
		row_times(&sb, r.ts, r.ts, r.ts, false, view.settled_at)
		strings.write_byte(&sb, '}')
		append(&l.rows, Phone_Row{id = id, json = strings.to_string(sb), sort = r.ts, snoozed = view.snoozed_until > 0, settled = view.settled_at > 0})
	}
}

@(private = "file")
list_notes :: proc(l: ^Phone_List) {
	now := diri_now_unix()
	for n in l.files.notes {
		view := l.files.views[n.id]
		_ = sbg_step(&view, {status = .Idle}, now)
		phone_list_saw_project(l, project_or(n.project, ""), "")
		append(&l.rows, Phone_Row{id = strings.clone(n.id, l.al), json = phone_note_row(n, view.settled_at, l.al, phone_d1_row_id(&l.files.d1, n.parent)), sort = n.updated, snoozed = view.snoozed_until > 0, settled = view.settled_at > 0})
	}
}

phone_note_row :: proc(n: Phone_Note_Row, settled_at: i64, al: mem.Allocator, parent := "") -> string {
	sb := strings.builder_make(al)
	row_head(&sb, n.id, "note", n.project, project_or(n.project, ""), n.title, "note")
	kv_str(&sb, "noteId", n.id)
	phone_row_parent(&sb, parent, false)
	strings.write_string(&sb, `,"status":{"idle":{}}`)
	row_times(&sb, n.created, n.updated, n.updated, false, settled_at)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

phone_list_json :: proc(sb: ^strings.Builder, l: ^Phone_List) {
	strings.write_string(sb, `{"host":"Your Mac","sessions":[`)
	for r, i in l.rows {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, r.json)
	}
	strings.write_string(sb, `],"projects":`)
	strings.write_string(sb, l.projects)
	strings.write_string(sb, `,"sidebar":{"projectOrder":`)
	strings.write_string(sb, l.order)
	strings.write_string(sb, `,"sessionOrder":[`)
	for r, i in l.rows {
		if i > 0 do strings.write_byte(sb, ',')
		phone_json_str(sb, r.id)
	}
	strings.write_string(sb, `],"pinnedSessions":[],"pinnedProjects":[],"reorderable":false}`)
	if len(l.spaces) > 0 {
		strings.write_string(sb, `,"spaces":`)
		strings.write_string(sb, l.spaces)
	} else if len(l.implicit_space) > 0 {
		strings.write_string(sb, `,"implicitSpace":`)
		strings.write_string(sb, l.implicit_space)
	}
	strings.write_byte(sb, '}')
}

// ── What a session id is ─────────────────────────────────────────────────────

Phone_Surface :: enum u8 {
	None,
	Chat,
	Term,
	Note,
}

@(private = "file")
Is_Chat :: struct {
	id: string,
	ok: bool,
}

phone_surface :: proc(id: string) -> Phone_Surface {
	if len(id) == 0 || len(id) > 160 do return .None
	if strings.has_prefix(id, REMOTE_ID_PREFIX) {
		_, ok := phone_remote_record(id[len(REMOTE_ID_PREFIX):])
		return ok ? .Term : .None
	}
	sync.mutex_lock(&g_files.mu)
	note := false
	for n in g_files.notes do if n.id == id do note = true
	sync.mutex_unlock(&g_files.mu)
	if !note {
		f := phone_files()
		for n in f.notes do if n.id == id do note = true
		phone_files_done(f)
	}
	// A note without a word isn't listed, but the phone that just made it can open it.
	if !note && strings.has_prefix(id, "note-") {
		p, safe := note_file_path(id, phone_notes_dir())
		note = safe && os.is_file(p)
	}
	if note do return .Note
	q := Is_Chat{id = id}
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Is_Chat) {
		i := store_find_thread(&d.state, q.id)
		q.ok = i >= 0 && !d.state.threads[i].closed_bg
	})
	if q.ok do return .Chat
	t := Phone_Term_Req{id = id}
	if phone_on_term_find(&t) do return .Term
	return .None
}

phone_on_term_find :: proc(q: ^Phone_Term_Req) -> bool {
	return phone_term_do(q) && q.found
}

// ── Telling the app ──────────────────────────────────────────────────────────
// Settled, seen, closed terminals and notes are the app's own facts. When it runs, it is told and
// does what a click there does; when it doesn't, the daemon writes the same files the app reads at
// launch.

phone_app_connected :: proc(d: ^Daemon) -> bool {
	for &c in d.clients do if c.is_app && !c.out_dead do return true
	return false
}

phone_tell_app :: proc(d: ^Daemon, action, key, value: string, extra := "") -> bool {
	if !phone_app_connected(d) do return false
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"phone_row","action":"%s","%s":`, action, key)
	phone_json_str(&sb, value)
	strings.write_string(&sb, extra)
	strings.write_byte(&sb, '}')
	for &c in d.clients do if c.is_app do _ = daemon_send_line(c.fd, strings.to_string(sb))
	return true
}

phone_write_value :: proc(sb: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null: strings.write_string(sb, "null")
	case json.Integer: fmt.sbprintf(sb, "%d", x)
	case json.Float:
		if abs(x) < 1 << 53 && x == json.Float(i64(x)) do fmt.sbprintf(sb, "%d", i64(x)) // a time, not 1.79e+09
		else do fmt.sbprintf(sb, "%v", x)
	case json.Boolean: fmt.sbprintf(sb, "%v", x)
	case json.String: phone_json_str(sb, x)
	case json.Array:
		strings.write_byte(sb, '[')
		for e, i in x {
			if i > 0 do strings.write_byte(sb, ',')
			phone_write_value(sb, e)
		}
		strings.write_byte(sb, ']')
	case json.Object:
		strings.write_byte(sb, '{')
		i := 0
		for k, e in x {
			if i > 0 do strings.write_byte(sb, ',')
			i += 1
			phone_json_str(sb, k)
			strings.write_byte(sb, ':')
			phone_write_value(sb, e)
		}
		strings.write_byte(sb, '}')
	case: strings.write_string(sb, "null")
	}
}

Phone_Mark :: enum u8 {
	Seen,
	Unread,
	Settle,
	Unsettle,
	Snooze,
	Wake,
}

// Main loop. `id` is the phone's id of the row.
phone_mark_row :: proc(d: ^Daemon, id: string, surface: Phone_Surface, mark: Phone_Mark, until: i64 = 0) -> bool {
	term := surface == .Term && !strings.has_prefix(id, REMOTE_ID_PREFIX)
	names := [Phone_Mark]string{.Seen = "seen", .Unread = "unread", .Settle = "settle", .Unsettle = "unsettle", .Snooze = "snooze", .Wake = "wake"}
	extra := mark == .Snooze ? fmt.tprintf(`,"until":%d`, until) : ""
	if phone_tell_app(d, names[mark], term ? "dt" : "id", id, extra) do return true
	if mark == .Unsettle || mark == .Settle do if ti := store_find_thread(&d.state, id); ti >= 0 && mark == .Unsettle && d.state.threads[ti].archived {
		d.state.threads[ti].archived = false
		daemon_save_state(d)
	}
	path := fmt.tprintf("%s/ui-state.json", phone_data_dir())
	root, read := store_read(.Ui_State, path)
	if root == nil {
		if read != .Missing do return false // never replace a file that couldn't be read
		root = make(json.Object, 4, context.temp_allocator)
		root["version"] = json.Integer(STORE_VERSION[.Ui_State])
	}
	threads, has := root["threads"].(json.Object)
	if !has do threads = make(json.Object, 4, context.temp_allocator)
	key := id
	e, _ := threads[key].(json.Object)
	if e == nil do e = make(json.Object, 4, context.temp_allocator)
	now := diri_now_unix()
	switch mark {
	case .Seen:
		e["last_viewed_at"] = json.Integer(now)
		e["unread"] = json.Boolean(false)
	case .Unread:
		e["unread"] = json.Boolean(true)
	case .Settle:
		e["settled_at"] = json.Integer(now)
		working := false
		if ti := store_find_thread(&d.state, id); ti >= 0 do working = thread_working(&d.state.threads[ti])
		e["settled_working"] = json.Boolean(working)
		for k in ([?]string{"snoozed_until", "snoozed_at", "woke_at", "unsettled_at"}) do e[k] = json.Integer(0)
	case .Unsettle:
		e["settled_at"] = json.Integer(0)
		e["settled_working"] = json.Boolean(false)
		e["unsettled_at"] = json.Integer(now)
	case .Snooze:
		e["snoozed_until"] = json.Integer(until)
		e["snoozed_at"] = json.Integer(now)
		e["woke_at"] = json.Integer(0)
		e["settled_at"] = json.Integer(0)
		e["settled_working"] = json.Boolean(false)
	case .Wake:
		e["snoozed_until"] = json.Integer(0)
		e["snoozed_at"] = json.Integer(0)
		e["woke_at"] = json.Integer(0)
	}
	if _, ok := e["last_viewed_at"]; !ok do e["last_viewed_at"] = json.Integer(1)
	threads[key] = e
	root["threads"] = threads
	sb := strings.builder_make(context.temp_allocator)
	phone_write_value(&sb, root)
	strings.write_byte(&sb, '\n')
	b := strings.to_string(sb)
	ok := diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(b), i32(len(b))) == 0
	phone_list_changed()
	return ok
}
