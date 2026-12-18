package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// TEAM WORKFLOW (persisted lead/worker roles, team runs, handoff memory,
// child worktree ownership, visible team status)
//
// Stored separately in ~/.diri-odin/teams.json (versioned, 0600 atomic write).
// Threads also carry optional additive `team_id`, `team_role`, `owned_worktree`
// fields in state.json (omitted when empty for full backward compatibility).
// ═════════════════════════════════════════════════════════════════════════════

TEAM_SCHEMA_VERSION :: 1
TEAM_FILE_NAME      :: "teams.json"
TEAM_MAX_HANDOFF    :: 64

Team_Status :: enum u8 {
	Active,
	Paused,
	Done,
	Failed,
	Cancelled,
}

Team_Member :: struct {
	session_id:    string,
	role:          string, // "lead", "worker", "reviewer", "tester"
	task:          string,
	worktree_path: string,
	branch:        string,
	status:        string, // "idle", "working", "done", "blocked", "failed"
	last_report:   string,
	updated_at:    i64,
}

Team_Handoff :: struct {
	key:             string,
	value:           string,
	from_session_id: string,
	updated_at:      i64,
}

Team_Run :: struct {
	id:              string,
	name:            string,
	goal:            string,
	status:          Team_Status,
	lead_session_id: string,
	cwd:             string,
	summary:         string,
	created_at:      i64,
	updated_at:      i64,
	members:         [dynamic]Team_Member,
	handoff:         [dynamic]Team_Handoff,
}

Team_Store :: struct {
	path:     string,
	loaded:   bool,
	next_seq: i64,
	runs:     [dynamic]Team_Run,
}

team_status_str :: proc(st: Team_Status) -> string {
	switch st {
	case .Active:    return "active"
	case .Paused:    return "paused"
	case .Done:      return "done"
	case .Failed:    return "failed"
	case .Cancelled: return "cancelled"
	}
	return "active"
}

team_status_parse :: proc(s: string) -> (Team_Status, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "active", "": return .Active, true
	case "paused":     return .Paused, true
	case "done":       return .Done, true
	case "failed":     return .Failed, true
	case "cancelled", "canceled": return .Cancelled, true
	}
	return .Active, false
}

team_role_normalize :: proc(s: string) -> (string, bool) {
	r := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch r {
	case "lead", "worker", "reviewer", "tester":
		return r, true
	case "":
		return "worker", true
	}
	return "", false
}

team_member_destroy :: proc(m: ^Team_Member) {
	delete(m.session_id)
	delete(m.role)
	delete(m.task)
	delete(m.worktree_path)
	delete(m.branch)
	delete(m.status)
	delete(m.last_report)
	m^ = {}
}

team_handoff_destroy :: proc(h: ^Team_Handoff) {
	delete(h.key)
	delete(h.value)
	delete(h.from_session_id)
	h^ = {}
}

team_run_destroy :: proc(r: ^Team_Run) {
	delete(r.id)
	delete(r.name)
	delete(r.goal)
	delete(r.lead_session_id)
	delete(r.cwd)
	delete(r.summary)
	for &m in r.members do team_member_destroy(&m)
	delete(r.members)
	for &h in r.handoff do team_handoff_destroy(&h)
	delete(r.handoff)
	r^ = {}
}

team_store_destroy :: proc(ts: ^Team_Store) {
	delete(ts.path)
	for &r in ts.runs do team_run_destroy(&r)
	delete(ts.runs)
	ts^ = {}
}

team_default_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/%s", diri_ensure_data_dir(), TEAM_FILE_NAME, allocator = allocator)
}

team_store_ensure_loaded :: proc(ts: ^Team_Store) {
	if ts.loaded do return
	if len(ts.path) == 0 do ts.path = team_default_path()
	team_store_load(ts, ts.path)
}

// ── Serialization (versioned, additive, atomic 0600) ─────────────────────────

team_write_run_json :: proc(sb: ^strings.Builder, r: ^Team_Run) {
	strings.write_string(sb, `{"id":`)
	json_write_str(sb, r.id)
	strings.write_string(sb, `,"name":`)
	json_write_str(sb, r.name)
	strings.write_string(sb, `,"goal":`)
	json_write_str(sb, r.goal)
	strings.write_string(sb, `,"status":`)
	json_write_str(sb, team_status_str(r.status))
	strings.write_string(sb, `,"lead_session_id":`)
	json_write_str(sb, r.lead_session_id)
	strings.write_string(sb, `,"cwd":`)
	json_write_str(sb, r.cwd)
	if len(r.summary) > 0 {
		strings.write_string(sb, `,"summary":`)
		json_write_str(sb, r.summary)
	}
	fmt.sbprintf(sb, `,"created_at":%d,"updated_at":%d,"members":[`, r.created_at, r.updated_at)
	for &m, i in r.members {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"session_id":`)
		json_write_str(sb, m.session_id)
		strings.write_string(sb, `,"role":`)
		json_write_str(sb, m.role)
		if len(m.task) > 0 {
			strings.write_string(sb, `,"task":`)
			json_write_str(sb, m.task)
		}
		if len(m.worktree_path) > 0 {
			strings.write_string(sb, `,"worktree_path":`)
			json_write_str(sb, m.worktree_path)
		}
		if len(m.branch) > 0 {
			strings.write_string(sb, `,"branch":`)
			json_write_str(sb, m.branch)
		}
		strings.write_string(sb, `,"status":`)
		json_write_str(sb, len(m.status) > 0 ? m.status : "idle")
		if len(m.last_report) > 0 {
			strings.write_string(sb, `,"last_report":`)
			json_write_str(sb, m.last_report)
		}
		fmt.sbprintf(sb, `,"updated_at":%d}`, m.updated_at)
	}
	strings.write_string(sb, `],"handoff":[`)
	for &h, i in r.handoff {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"key":`)
		json_write_str(sb, h.key)
		strings.write_string(sb, `,"value":`)
		json_write_str(sb, h.value)
		if len(h.from_session_id) > 0 {
			strings.write_string(sb, `,"from_session_id":`)
			json_write_str(sb, h.from_session_id)
		}
		fmt.sbprintf(sb, `,"updated_at":%d}`, h.updated_at)
	}
	strings.write_string(sb, `]}`)
}

team_store_save :: proc(ts: ^Team_Store) -> bool {
	if len(ts.path) == 0 do ts.path = team_default_path()
	if slash := strings.last_index_byte(ts.path, '/'); slash > 0 {
		dir := ts.path[:slash]
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"teams":[`, TEAM_SCHEMA_VERSION)
	for &r, i in ts.runs {
		if i > 0 do strings.write_byte(&sb, ',')
		team_write_run_json(&sb, &r)
	}
	strings.write_string(&sb, "]}\n")
	payload := strings.to_string(sb)
	bytes := transmute([]u8)payload
	return diri_atomic_write_file(strings.clone_to_cstring(ts.path, context.temp_allocator), raw_data(bytes), i32(len(bytes))) == 0
}

team_store_load :: proc(ts: ^Team_Store, path: string) {
	ts.loaded = true
	if len(path) == 0 do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	arr, has_arr := root["teams"].(json.Array)
	if !has_arr do return

	for &r in ts.runs do team_run_destroy(&r)
	clear(&ts.runs)

	for item in arr {
		ro, ok := item.(json.Object)
		if !ok do continue
		id := json_obj_str(ro, "id", "")
		if len(id) == 0 do continue
		st, _ := team_status_parse(json_obj_str(ro, "status", "active"))
		r := Team_Run{
			id              = strings.clone(id),
			name            = strings.clone(json_obj_str(ro, "name", id)),
			goal            = strings.clone(json_obj_str(ro, "goal", "")),
			status          = st,
			lead_session_id = strings.clone(json_obj_str(ro, "lead_session_id", "")),
			cwd             = strings.clone(json_obj_str(ro, "cwd", "")),
			summary         = strings.clone(json_obj_str(ro, "summary", "")),
			created_at      = json_obj_i64(ro, "created_at", 0),
			updated_at      = json_obj_i64(ro, "updated_at", 0),
		}
		if marr, mok := ro["members"].(json.Array); mok {
			for mv in marr {
				mo := mv.(json.Object) or_continue
				sid := json_obj_str(mo, "session_id", "")
				if len(sid) == 0 do continue
				append(&r.members, Team_Member{
					session_id    = strings.clone(sid),
					role          = strings.clone(json_obj_str(mo, "role", "worker")),
					task          = strings.clone(json_obj_str(mo, "task", "")),
					worktree_path = strings.clone(json_obj_str(mo, "worktree_path", "")),
					branch        = strings.clone(json_obj_str(mo, "branch", "")),
					status        = strings.clone(json_obj_str(mo, "status", "idle")),
					last_report   = strings.clone(json_obj_str(mo, "last_report", "")),
					updated_at    = json_obj_i64(mo, "updated_at", 0),
				})
			}
		}
		if harr, hok := ro["handoff"].(json.Array); hok {
			for hv in harr {
				ho := hv.(json.Object) or_continue
				k := json_obj_str(ho, "key", "")
				if len(k) == 0 do continue
				append(&r.handoff, Team_Handoff{
					key             = strings.clone(k),
					value           = strings.clone(json_obj_str(ho, "value", "")),
					from_session_id = strings.clone(json_obj_str(ho, "from_session_id", "")),
					updated_at      = json_obj_i64(ho, "updated_at", 0),
				})
			}
		}
		append(&ts.runs, r)
	}
}

// ── Queries & mutations ──────────────────────────────────────────────────────

team_find :: proc(ts: ^Team_Store, id_or_name: string) -> int {
	q := strings.trim_space(id_or_name)
	if len(q) == 0 do return -1
	for &r, i in ts.runs do if r.id == q do return i
	for &r, i in ts.runs do if strings.equal_fold(r.name, q) do return i
	return -1
}

team_find_by_session :: proc(ts: ^Team_Store, session_id: string) -> (run_idx: int, member_idx: int) {
	if len(session_id) == 0 do return -1, -1
	for &r, ri in ts.runs {
		if r.lead_session_id == session_id {
			for &m, mi in r.members do if m.session_id == session_id do return ri, mi
			return ri, -1
		}
		for &m, mi in r.members do if m.session_id == session_id do return ri, mi
	}
	return -1, -1
}

// Returns the session_id and team_id that currently owns `worktree_path` (active teams only).
team_worktree_owner :: proc(ts: ^Team_Store, worktree_path: string) -> (team_id: string, session_id: string, role: string, owned: bool) {
	want := strings.trim_right(strings.trim_space(worktree_path), "/")
	if len(want) == 0 do return "", "", "", false
	for &r in ts.runs {
		if r.status != .Active && r.status != .Paused do continue
		for &m in r.members {
			if len(m.worktree_path) > 0 && strings.trim_right(m.worktree_path, "/") == want {
				return r.id, m.session_id, m.role, true
			}
		}
	}
	return "", "", "", false
}

team_create :: proc(ts: ^Team_Store, name, goal, lead_session_id, cwd: string) -> (idx: int, err: string) {
	team_store_ensure_loaded(ts)
	clean_name := strings.trim_space(name)
	if len(clean_name) == 0 do return -1, "Missing team name"
	now := diri_now_unix()
	ts.next_seq += 1
	r := Team_Run{
		id              = fmt.aprintf("team-%d-%d", now, ts.next_seq),
		name            = strings.clone(clean_name),
		goal            = strings.clone(strings.trim_space(goal)),
		status          = .Active,
		lead_session_id = strings.clone(strings.trim_space(lead_session_id)),
		cwd             = strings.clone(strings.trim_space(cwd)),
		created_at      = now,
		updated_at      = now,
	}
	if len(r.lead_session_id) > 0 {
		append(&r.members, Team_Member{
			session_id = strings.clone(r.lead_session_id),
			role       = strings.clone("lead"),
			status     = strings.clone("idle"),
			updated_at = now,
		})
	}
	inject_at(&ts.runs, 0, r)
	_ = team_store_save(ts)
	return 0, ""
}

team_assign_member :: proc(
	ts: ^Team_Store,
	team_id_or_name: string,
	session_id: string,
	role_raw: string,
	task := "",
	worktree_path := "",
	branch := "",
	status := "",
) -> (run_idx: int, err: string) {
	team_store_ensure_loaded(ts)
	ri := team_find(ts, team_id_or_name)
	if ri < 0 do return -1, fmt.tprintf("No such team: %s", team_id_or_name)
	sid := strings.trim_space(session_id)
	if len(sid) == 0 do return -1, "Missing session_id"
	role, rok := team_role_normalize(role_raw)
	if !rok do return -1, "Unknown role (use lead, worker, reviewer, or tester)"

	wt := strings.trim_right(strings.trim_space(worktree_path), "/")
	if len(wt) > 0 {
		// Prevent silent child worktree ownership collision with another active member.
		ot, osid, _, owned := team_worktree_owner(ts, wt)
		if owned && osid != sid {
			return -1, fmt.tprintf("Worktree %s is already owned by session %s in team %s", wt, osid, ot)
		}
	}

	r := &ts.runs[ri]
	now := diri_now_unix()
	if role == "lead" {
		delete(r.lead_session_id)
		r.lead_session_id = strings.clone(sid)
	}
	mi := -1
	for &m, i in r.members do if m.session_id == sid { mi = i; break }
	if mi >= 0 {
		m := &r.members[mi]
		delete(m.role); m.role = strings.clone(role)
		if len(task) > 0 { delete(m.task); m.task = strings.clone(strings.trim_space(task)) }
		if len(wt) > 0 { delete(m.worktree_path); m.worktree_path = strings.clone(wt) }
		if len(branch) > 0 { delete(m.branch); m.branch = strings.clone(strings.trim_space(branch)) }
		if len(status) > 0 { delete(m.status); m.status = strings.clone(strings.trim_space(status)) }
		m.updated_at = now
	} else {
		append(&r.members, Team_Member{
			session_id    = strings.clone(sid),
			role          = strings.clone(role),
			task          = strings.clone(strings.trim_space(task)),
			worktree_path = strings.clone(wt),
			branch        = strings.clone(strings.trim_space(branch)),
			status        = strings.clone(len(status) > 0 ? strings.trim_space(status) : "idle"),
			updated_at    = now,
		})
	}
	r.updated_at = now
	_ = team_store_save(ts)
	return ri, ""
}

team_set_handoff :: proc(ts: ^Team_Store, team_id_or_name, key, value, from_session_id: string) -> (run_idx: int, err: string) {
	team_store_ensure_loaded(ts)
	ri := team_find(ts, team_id_or_name)
	if ri < 0 do return -1, fmt.tprintf("No such team: %s", team_id_or_name)
	k := strings.trim_space(key)
	if len(k) == 0 do return -1, "Missing handoff key"
	v := strings.trim_space(value)
	now := diri_now_unix()
	r := &ts.runs[ri]

	for &h in r.handoff {
		if h.key == k {
			delete(h.value); h.value = strings.clone(v)
			delete(h.from_session_id); h.from_session_id = strings.clone(strings.trim_space(from_session_id))
			h.updated_at = now
			r.updated_at = now
			_ = team_store_save(ts)
			return ri, ""
		}
	}
	if len(r.handoff) >= TEAM_MAX_HANDOFF {
		team_handoff_destroy(&r.handoff[0])
		ordered_remove(&r.handoff, 0)
	}
	append(&r.handoff, Team_Handoff{
		key             = strings.clone(k),
		value           = strings.clone(v),
		from_session_id = strings.clone(strings.trim_space(from_session_id)),
		updated_at      = now,
	})
	r.updated_at = now
	_ = team_store_save(ts)
	return ri, ""
}

team_complete :: proc(ts: ^Team_Store, team_id_or_name: string, status: Team_Status, summary: string) -> (run_idx: int, err: string) {
	team_store_ensure_loaded(ts)
	ri := team_find(ts, team_id_or_name)
	if ri < 0 do return -1, fmt.tprintf("No such team: %s", team_id_or_name)
	r := &ts.runs[ri]
	r.status = status
	if len(strings.trim_space(summary)) > 0 {
		delete(r.summary)
		r.summary = strings.clone(strings.trim_space(summary))
	}
	r.updated_at = diri_now_unix()
	_ = team_store_save(ts)
	return ri, ""
}

// Formats shared team handoff memory cleanly for worker prompt injection.
team_handoff_context_prompt :: proc(r: ^Team_Run, allocator := context.temp_allocator) -> string {
	if r == nil || (len(r.goal) == 0 && len(r.handoff) == 0) do return ""
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "[Team %s", r.name)
	if len(r.goal) > 0 do fmt.sbprintf(&sb, " — %s", r.goal)
	strings.write_string(&sb, "]\n")
	for &h in r.handoff {
		fmt.sbprintf(&sb, "- %s: %s\n", h.key, h.value)
	}
	return strings.to_string(sb)
}

// Quiet, plain-sentence visible status for existing UI surfaces (anti-slop: no badges, emojis, or eyebrows).
team_visible_status_line :: proc(r: ^Team_Run, allocator := context.temp_allocator) -> string {
	if r == nil do return ""
	working, done, failed, blocked := 0, 0, 0, 0
	for &m in r.members {
		switch m.status {
		case "working": working += 1
		case "done":    done += 1
		case "failed":  failed += 1
		case "blocked": blocked += 1
		}
	}
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, r.name)
	wrote := false
	push :: proc(sb: ^strings.Builder, wrote: ^bool, n: int, word: string) {
		if n <= 0 do return
		strings.write_string(sb, " · ")
		fmt.sbprintf(sb, "%d %s", n, word)
		wrote^ = true
	}
	push(&sb, &wrote, working, "working")
	push(&sb, &wrote, blocked, "blocked")
	push(&sb, &wrote, failed, "failed")
	push(&sb, &wrote, done, "done")
	if !wrote && len(r.members) > 0 {
		fmt.sbprintf(&sb, " · %d %s", len(r.members), len(r.members) == 1 ? "member" : "members")
	}
	return strings.to_string(sb)
}

// Live visible team status computed directly from synced Store_Threads (zero disk/socket I/O on client frames).
team_visible_status_from_threads :: proc(threads: []Store_Thread, team_id: string, allocator := context.temp_allocator) -> (line: string, working: int, total: int) {
	if len(team_id) == 0 do return "", 0, 0
	done, failed := 0, 0
	for &th in threads {
		if th.team_id != team_id || th.archived do continue
		total += 1
		if thread_working(&th) do working += 1
		else if len(th.last_error) > 0 do failed += 1
		else if len(th.messages) > 0 do done += 1
	}
	if total <= 1 do return "", working, total
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "Team (%d)", total)
	if working > 0 do fmt.sbprintf(&sb, " · %d working", working)
	if failed > 0 do fmt.sbprintf(&sb, " · %d failed", failed)
	if working == 0 && failed == 0 && done > 0 do fmt.sbprintf(&sb, " · %d done", done)
	return strings.to_string(sb), working, total
}

// ── Daemon integration ───────────────────────────────────────────────────────

team_daemon_sync_thread :: proc(d: ^Daemon, tid: string, status: string, report := "") {
	if d == nil || len(tid) == 0 do return
	team_store_ensure_loaded(&d.teams)
	ri, mi := team_find_by_session(&d.teams, tid)
	if ri < 0 || mi < 0 do return
	m := &d.teams.runs[ri].members[mi]
	if len(status) > 0 && m.status != status {
		delete(m.status)
		m.status = strings.clone(status)
	}
	if len(report) > 0 {
		delete(m.last_report)
		m.last_report = strings.clone(report)
	}
	now := diri_now_unix()
	m.updated_at = now
	d.teams.runs[ri].updated_at = now
	_ = team_store_save(&d.teams)
}

team_daemon_attach_thread :: proc(d: ^Daemon, th: ^Store_Thread, req_team_id, req_role, req_worktree, req_branch, req_task: string) {
	if d == nil || th == nil do return
	team_store_ensure_loaded(&d.teams)

	tid := strings.trim_space(req_team_id)
	role := strings.trim_space(req_role)
	if len(tid) == 0 && len(th.parent_id) > 0 {
		// Inherit parent's team automatically when parent is part of an active team.
		if pi := store_find_thread(&d.state, th.parent_id); pi >= 0 && len(d.state.threads[pi].team_id) > 0 {
			tid = d.state.threads[pi].team_id
		} else if pri, _ := team_find_by_session(&d.teams, th.parent_id); pri >= 0 && d.teams.runs[pri].status == .Active {
			tid = d.teams.runs[pri].id
		}
	}
	if len(tid) == 0 do return
	ri := team_find(&d.teams, tid)
	if ri < 0 do return

	norm_role, rok := team_role_normalize(len(role) > 0 ? role : "worker")
	if !rok do norm_role = "worker"

	owned_wt := strings.trim_right(strings.trim_space(req_worktree), "/")
	delete(th.team_id); th.team_id = strings.clone(d.teams.runs[ri].id)
	delete(th.team_role); th.team_role = strings.clone(norm_role)
	if len(owned_wt) > 0 {
		delete(th.owned_worktree); th.owned_worktree = strings.clone(owned_wt)
	}
	_, _ = team_assign_member(&d.teams, d.teams.runs[ri].id, th.id, norm_role, req_task, owned_wt, req_branch, th.running ? "working" : "idle")
}

@(private = "file")
team_reply_err :: proc(fd: i32, msg: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":`)
	json_write_str(&sb, msg)
	strings.write_byte(&sb, '}')
	out := strings.to_string(sb)
	if fd >= 0 do daemon_send_line(fd, out)
	return out
}

// Handles additive `team_*` daemon ops; returns `(handled, response_json)`.
team_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> (handled: bool, reply: string) {
	switch op {
	case "team_list":
		team_store_ensure_loaded(&d.teams)
		status_f := strings.to_lower(strings.trim_space(json_obj_str(obj, "status", "")), context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"version":1,"teams":[`)
		emitted := 0
		for &r in d.teams.runs {
			if len(status_f) > 0 && status_f != "all" && team_status_str(r.status) != status_f do continue
			if emitted > 0 do strings.write_byte(&sb, ',')
			team_write_run_json(&sb, &r)
			emitted += 1
		}
		fmt.sbprintf(&sb, `],"count":%d}`, emitted)
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "team_create":
		name := json_obj_str(obj, "name", "")
		goal := json_obj_str(obj, "goal", "")
		lead := json_obj_str(obj, "lead_session_id", "")
		cwd := json_obj_str(obj, "cwd", "")
		if len(cwd) == 0 && len(lead) > 0 {
			if li := store_find_thread(&d.state, lead); li >= 0 do cwd = d.state.threads[li].cwd
		}
		idx, err := team_create(&d.teams, name, goal, lead, cwd)
		if len(err) > 0 do return true, team_reply_err(client_fd, err)
		r := &d.teams.runs[idx]
		if len(lead) > 0 {
			if li := store_find_thread(&d.state, lead); li >= 0 {
				delete(d.state.threads[li].team_id); d.state.threads[li].team_id = strings.clone(r.id)
				delete(d.state.threads[li].team_role); d.state.threads[li].team_role = strings.clone("lead")
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}
		hooks_ext_emit("team.created", fmt.tprintf(`{{"team_id":"%s","name":"%s"}}`, r.id, r.name))
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"team":`)
		team_write_run_json(&sb, r)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "team_status":
		team_store_ensure_loaded(&d.teams)
		id := json_obj_str(obj, "team_id", "")
		if len(id) == 0 {
			sid := json_obj_str(obj, "session_id", "")
			if ri, _ := team_find_by_session(&d.teams, sid); ri >= 0 do id = d.teams.runs[ri].id
		}
		ri := team_find(&d.teams, id)
		if ri < 0 do return true, team_reply_err(client_fd, fmt.tprintf("No such team: %s", id))
		r := &d.teams.runs[ri]
		// Refresh live running status from daemon threads before responding.
		for &m in r.members {
			if ti := store_find_thread(&d.state, m.session_id); ti >= 0 {
				th := &d.state.threads[ti]
				if thread_working(th) && m.status != "working" {
					delete(m.status); m.status = strings.clone("working")
				}
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"summary_line":`)
		json_write_str(&sb, team_visible_status_line(r))
		strings.write_string(&sb, `,"team":`)
		team_write_run_json(&sb, r)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "team_assign":
		tid := json_obj_str(obj, "team_id", "")
		sid := json_obj_str(obj, "session_id", "")
		role := json_obj_str(obj, "role", "worker")
		task := json_obj_str(obj, "task", "")
		wt := json_obj_str(obj, "worktree_path", "")
		br := json_obj_str(obj, "branch", "")
		st := json_obj_str(obj, "status", "")
		ri, err := team_assign_member(&d.teams, tid, sid, role, task, wt, br, st)
		if len(err) > 0 do return true, team_reply_err(client_fd, err)
		r := &d.teams.runs[ri]
		if ti := store_find_thread(&d.state, sid); ti >= 0 {
			th := &d.state.threads[ti]
			delete(th.team_id); th.team_id = strings.clone(r.id)
			norm_role, _ := team_role_normalize(role)
			delete(th.team_role); th.team_role = strings.clone(norm_role)
			if len(wt) > 0 {
				delete(th.owned_worktree); th.owned_worktree = strings.clone(strings.trim_right(strings.trim_space(wt), "/"))
			}
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"team":`)
		team_write_run_json(&sb, r)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "team_handoff":
		tid := json_obj_str(obj, "team_id", "")
		key := json_obj_str(obj, "key", "")
		val := json_obj_str(obj, "value", "")
		from_sid := json_obj_str(obj, "from_session_id", "")
		ri, err := team_set_handoff(&d.teams, tid, key, val, from_sid)
		if len(err) > 0 do return true, team_reply_err(client_fd, err)
		r := &d.teams.runs[ri]
		hooks_ext_emit("team.handoff", fmt.tprintf(`{{"team_id":"%s","key":"%s"}}`, r.id, key))
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"team":`)
		team_write_run_json(&sb, r)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "team_memory":
		team_store_ensure_loaded(&d.teams)
		tid := json_obj_str(obj, "team_id", "")
		ri := team_find(&d.teams, tid)
		if ri < 0 do return true, team_reply_err(client_fd, fmt.tprintf("No such team: %s", tid))
		r := &d.teams.runs[ri]
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"team_id":`)
		json_write_str(&sb, r.id)
		strings.write_string(&sb, `,"prompt_context":`)
		json_write_str(&sb, team_handoff_context_prompt(r))
		strings.write_string(&sb, `,"handoff":[`)
		for &h, i in r.handoff {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"key":`)
			json_write_str(&sb, h.key)
			strings.write_string(&sb, `,"value":`)
			json_write_str(&sb, h.value)
			strings.write_string(&sb, `,"from_session_id":`)
			json_write_str(&sb, h.from_session_id)
			fmt.sbprintf(&sb, `,"updated_at":%d}`, h.updated_at)
		}
		strings.write_string(&sb, "]}")
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "team_complete":
		tid := json_obj_str(obj, "team_id", "")
		st_raw := json_obj_str(obj, "status", "done")
		st, ok := team_status_parse(st_raw)
		if !ok do return true, team_reply_err(client_fd, "Unknown team status (use active, paused, done, failed, or cancelled)")
		summary := json_obj_str(obj, "summary", "")
		ri, err := team_complete(&d.teams, tid, st, summary)
		if len(err) > 0 do return true, team_reply_err(client_fd, err)
		r := &d.teams.runs[ri]
		hooks_ext_emit("team.completed", fmt.tprintf(`{{"team_id":"%s","status":"%s"}}`, r.id, team_status_str(r.status)))
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"team":`)
		team_write_run_json(&sb, r)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out
	}
	return false, ""
}

// ── Compact MCP tool: `diri_team` ────────────────────────────────────────────
// Kept terse to stay well inside `token_cost_tests.odin`'s MCP schema budget.

TEAM_MCP_TOOL_JSON :: `{"name":"diri_team","description":"Team runs, roles, worktree ownership & handoff memory (list|create|status|assign|handoff|memory|complete).","inputSchema":{"type":"object","properties":{"action":{"type":"string"}},"required":["action"]}}`

mcp_tool_team :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	act := strings.to_lower(strings.trim_space(json_obj_str(args, "action", "")), context.temp_allocator)
	op := ""
	switch act {
	case "list":     op = "team_list"
	case "create":   op = "team_create"
	case "status":   op = "team_status"
	case "assign":   op = "team_assign"
	case "handoff":  op = "team_handoff"
	case "memory":   op = "team_memory"
	case "complete": op = "team_complete"
	case:
		return strings.clone("Unknown team action (use list, create, status, assign, handoff, memory, or complete)", allocator), true
	}

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":`)
	json_write_str(&sb, op)
	for k in ([?]string{"team_id", "name", "goal", "session_id", "lead_session_id", "role", "task", "worktree_path", "branch", "key", "value", "status", "summary", "cwd", "from_session_id"}) {
		if v := json_obj_str(args, k, ""); len(v) > 0 {
			strings.write_byte(&sb, ',')
			json_write_str(&sb, k)
			strings.write_byte(&sb, ':')
			json_write_str(&sb, v)
		}
	}
	if len(srv.caller_session_id) > 0 {
		if act == "create" && len(json_obj_str(args, "lead_session_id", "")) == 0 {
			strings.write_string(&sb, `,"lead_session_id":`)
			json_write_str(&sb, srv.caller_session_id)
		}
		if act == "handoff" && len(json_obj_str(args, "from_session_id", "")) == 0 {
			strings.write_string(&sb, `,"from_session_id":`)
			json_write_str(&sb, srv.caller_session_id)
		}
		if act == "status" && len(json_obj_str(args, "team_id", "")) == 0 && len(json_obj_str(args, "session_id", "")) == 0 {
			strings.write_string(&sb, `,"session_id":`)
			json_write_str(&sb, srv.caller_session_id)
		}
	}
	strings.write_byte(&sb, '}')
	op_json := strings.to_string(sb)

	if srv.direct_daemon != nil {
		val, perr := json.parse(transmute([]u8)op_json, allocator = context.temp_allocator)
		if perr != .None do return strings.clone("Invalid team request", allocator), true
		_, reply := team_daemon_handle_op(srv.direct_daemon, -1, op, val.(json.Object))
		is_err := strings.contains(reply, `"ok":false`)
		return strings.clone(reply, allocator), is_err
	}

	connected, mcp_res, snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, op_json, 2500, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) == 0 do return strings.clone("No response from daemon for team op", allocator), true
	is_err := strings.contains(mcp_res, `"ok":false`)
	return strings.clone(mcp_res, allocator), is_err
}
