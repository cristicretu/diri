package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// Phone notifications. Each Mac is the sole stateful registry of its paired phones' APNs device
// tokens (phone-push.json, 0600, beside the pairing token). The iPhone gets its 64-hex APNs token
// from Apple and registers it directly on each paired Mac (POST /api/push, protected by the Mac's
// existing pairing auth). When a session starts needing the user and they are away from the Mac,
// the Mac posts the notification to the stateless APNs signer Worker (push.diri.sh/v1/send).
//
//   phone ──POST /api/push {id, token, sandbox, name?}──▶ Mac (phone-push.json, 0600)
//   Mac   ──POST {DIRI_PUSH_URL}/v1/send {token, ...}──▶ stateless signer ──▶ Apple ──▶ phone
//
// What leaves the Mac: the session id, the agent + project folder label (never a session title,
// prompt, command, or file path), the generic banner line, and the pending approval's "<id>@<seq>".
//
// The daemon owns writes to phone-push.json (POST/DELETE /api/push, revocations, and 410 prunes
// forwarded from the app via phone_push_prune); the app reloads the file whenever it changes.

PUSH_URL_DEFAULT :: "https://push.diri.sh"
PUSH_TARGETS_MAX :: 8
PUSH_PRUNES_MAX :: 16
PUSH_AWAY_IDLE_S :: 120.0 // the Mac counts as unattended after two minutes without input
PUSH_RATE_MAX :: 3        // pushes per window; past it, one summary until the window clears
PUSH_RATE_WINDOW_S :: 10.0
PUSH_TITLE_MAX :: 120
PUSH_BODY_MAX :: 240
PUSH_ID_MAX :: 160
PUSH_TOKEN_LEN :: 64

Push_Target :: struct {
	id:       string, // per-device id chosen by the phone
	token:    string, // 64-hex lowercase APNs device token
	sandbox:  bool,   // true for debug iOS builds (Apple sandbox APNs)
	name:     string,
	added_at: i64,
}

Push_Prune :: struct {
	id:    string,
	token: string,
}

Push_Verdict :: enum u8 {
	Send,
	Summary,
	Drop,
}

Push_Rate :: struct {
	at:         [PUSH_RATE_MAX]f64,
	ids:        [PUSH_RATE_MAX][PUSH_ID_MAX]u8,
	id_lens:    [PUSH_RATE_MAX]int,
	n:          int,
	summarized: bool,
	overflow:   int, // fires past the cap in this window, for the summary's count
}

// One APNs signer request, ready to send.
Push_Send :: struct {
	id:    string,
	token: string,
	body:  string,
}

Push_State :: struct {
	mu:             sync.Mutex,
	loaded:         bool,
	targets:        [dynamic]Push_Target,
	rate:           Push_Rate,
	pending_prunes: [dynamic]Push_Prune,
	has_prunes:     bool, // atomic fast-path flag checked each frame in alerts_tick
	sent_ok:        int,
	sent_fail:      int,
	last_code:      i32,
	file_ns:        i64, // phone-push.json as last read: modification time and size (-1: missing)
	file_size:      i64,
}

g_push: Push_State
g_push_dir_override: string // tests: the folder instead of the phone pairing folder

// ── Targets ──────────────────────────────────────────────────────────────────

push_id_valid :: proc(s: string) -> bool {
	if len(s) < 8 || len(s) > 64 do return false
	for c in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
		if !ok do return false
	}
	return true
}

push_token_valid :: proc(s: string) -> bool {
	if len(s) != PUSH_TOKEN_LEN do return false
	for c in transmute([]u8)s {
		ok := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
		if !ok do return false
	}
	return true
}

push_token_lower :: proc(s: string, allocator := context.temp_allocator) -> string {
	return strings.to_lower(s, allocator)
}

push_target_destroy :: proc(t: ^Push_Target) {
	delete(t.id)
	delete(t.token)
	delete(t.name)
	t^ = {}
}

push_prune_destroy :: proc(p: ^Push_Prune) {
	delete(p.id)
	delete(p.token)
	p^ = {}
}

// Replaces any target with the same id OR the same APNs token; past the cap the oldest goes.
push_targets_add :: proc(list: ^[dynamic]Push_Target, id, token: string, sandbox: bool, name: string, now_ms: i64) {
	norm := push_token_lower(token)
	for i := len(list) - 1; i >= 0; i -= 1 {
		if list[i].id != id && list[i].token != norm do continue
		push_target_destroy(&list[i])
		ordered_remove(list, i)
	}
	for len(list) >= PUSH_TARGETS_MAX {
		oldest := 0
		for t, i in list do if t.added_at < list[oldest].added_at do oldest = i
		push_target_destroy(&list[oldest])
		ordered_remove(list, oldest)
	}
	append(list, Push_Target{
		id       = strings.clone(id),
		token    = strings.clone(norm),
		sandbox  = sandbox,
		name     = strings.clone(phone_clip(name, 80)),
		added_at = now_ms,
	})
}

push_targets_remove :: proc(list: ^[dynamic]Push_Target, id: string) -> bool {
	for &t, i in list {
		if t.id != id do continue
		push_target_destroy(&t)
		ordered_remove(list, i)
		return true
	}
	return false
}

// Removes a target only when both id and token still match: a 410 from an earlier send never
// evicts a fresh token the phone has already re-registered under the same id.
push_targets_remove_if_match :: proc(list: ^[dynamic]Push_Target, id, token: string) -> bool {
	norm := push_token_lower(token)
	for &t, i in list {
		if t.id != id || t.token != norm do continue
		push_target_destroy(&t)
		ordered_remove(list, i)
		return true
	}
	return false
}

push_targets_clear :: proc(list: ^[dynamic]Push_Target) {
	for &t in list do push_target_destroy(&t)
	clear(list)
}

push_targets_encode :: proc(list: []Push_Target, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"v":2,"targets":[`)
	for t, i in list {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, t.id)
		strings.write_string(&sb, `,"token":`)
		json_write_str(&sb, t.token)
		strings.write_string(&sb, t.sandbox ? `,"sandbox":true` : `,"sandbox":false`)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, t.name)
		fmt.sbprintf(&sb, `,"added_at":%d}`, t.added_at)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// Anything it doesn't recognise is skipped: a bad or older-format entry never takes the others with it.
push_targets_decode :: proc(list: ^[dynamic]Push_Target, data: string) {
	v, err := json.parse(transmute([]u8)data, allocator = context.temp_allocator)
	if err != .None do return
	o, ok := v.(json.Object)
	if !ok do return
	arr, has := o["targets"].(json.Array)
	if !has do return
	for e in arr {
		to := e.(json.Object) or_continue
		id := json_obj_str(to, "id", "")
		token := json_obj_str(to, "token", "")
		if !push_id_valid(id) || !push_token_valid(token) do continue
		sandbox := json_obj_bool(to, "sandbox", false)
		at: i64 = 0
		if n, isn := to["added_at"].(json.Float); isn do at = i64(n)
		else if n, isi := to["added_at"].(json.Integer); isi do at = i64(n)
		push_targets_add(list, id, token, sandbox, json_obj_str(to, "name", ""), at)
	}
}

push_dir :: proc() -> string {
	if len(g_push_dir_override) > 0 do return g_push_dir_override
	return phone_auth_dir()
}

@(private = "file")
push_file :: proc() -> string {
	return fmt.tprintf("%s/phone-push.json", push_dir())
}

// Call with g_push.mu held. A stat each time: the other process may have changed the file.
@(private = "file")
push_load_locked :: proc() {
	path := push_file()
	st, serr := os.stat(path, context.temp_allocator)
	ns, size: i64 = 0, -1
	if serr == nil do ns, size = time.to_unix_nanoseconds(st.modification_time), st.size
	if g_push.loaded && ns == g_push.file_ns && size == g_push.file_size do return
	g_push.loaded = true
	g_push.file_ns, g_push.file_size = ns, size
	push_targets_clear(&g_push.targets)
	if size < 0 || size > 1 << 20 do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	push_targets_decode(&g_push.targets, string(data))
}

push_targets_clone :: proc(list: []Push_Target) -> [dynamic]Push_Target {
	out := make([dynamic]Push_Target, 0, len(list))
	for t in list do append(&out, Push_Target{
		id       = strings.clone(t.id),
		token    = strings.clone(t.token),
		sandbox  = t.sandbox,
		name     = strings.clone(t.name),
		added_at = t.added_at,
	})
	return out
}

// Tests: force push_commit_locked to fail before touching the file.
g_push_test_fail_write := false

// Call with g_push.mu held. The list in memory changes only once the file has: a failed write
// leaves both as they were, so a retry does the work again. Written with owner-only 0600 mode.
@(private = "file")
push_commit_locked :: proc(next: ^[dynamic]Push_Target) -> bool {
	dir := push_dir()
	if !os.exists(dir) do _ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	body := push_targets_encode(next[:])
	fail := false
	when ODIN_TEST do fail = g_push_test_fail_write
	if fail || diri_atomic_write_file(strings.clone_to_cstring(push_file(), context.temp_allocator), raw_data(body), i32(len(body))) != 0 {
		push_targets_clear(next)
		delete(next^)
		next^ = nil
		return false
	}
	push_targets_clear(&g_push.targets)
	delete(g_push.targets)
	g_push.targets = next^
	next^ = nil
	g_push.loaded = false // read back once, so the recorded size and time are this write's
	push_load_locked()
	return true
}

// Phone access off, a new pairing code or a removed phone: no phone keeps getting notifications.
// Paired phones register again when they next connect.
push_forget_all :: proc() {
	sync.mutex_guard(&g_push.mu)
	path := push_file()
	if os.remove(path) != nil && os.exists(path) { // can't unlink: leave an empty list in its place
		empty := `{"v":2,"targets":[]}`
		_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(empty), i32(len(empty)))
	}
	push_targets_clear(&g_push.targets)
	g_push.loaded = false
	push_load_locked()
}

// Daemon-side 410 prune: removes a dead APNs token from phone-push.json so it never resurrects on
// restart. Only removes when both id and token still match.
push_prune_target :: proc(id, token: string) -> bool {
	if !push_id_valid(id) || !push_token_valid(token) do return false
	sync.mutex_guard(&g_push.mu)
	push_load_locked()
	next := push_targets_clone(g_push.targets[:])
	if !push_targets_remove_if_match(&next, id, token) {
		push_targets_clear(&next)
		delete(next)
		return false
	}
	return push_commit_locked(&next)
}

push_has_targets :: proc() -> bool {
	return push_target_count() > 0
}

push_target_count :: proc() -> int {
	sync.mutex_guard(&g_push.mu)
	push_load_locked()
	return len(g_push.targets)
}

// Tests: forget what was loaded, so the next call reads the folder again.
push_reset :: proc() {
	sync.mutex_guard(&g_push.mu)
	push_targets_clear(&g_push.targets)
	delete(g_push.targets)
	g_push.targets = nil
	for &p in g_push.pending_prunes do push_prune_destroy(&p)
	delete(g_push.pending_prunes)
	g_push.pending_prunes = nil
	sync.atomic_store(&g_push.has_prunes, false)
	g_push.loaded = false
	g_push.rate = {}
	g_push_test_fail_write = false
}

// ── Gateway ──────────────────────────────────────────────────────────────────

// Tests: what the re-check at the write says.
g_push_test_admitted := true

// Checked again under g_push.mu right before saving: access turned off, a new code or a removed
// phone between admitting the request and now must not bring the phone back. Revoking clears the
// registry under the same lock, after the change, so one of the two always sees the other.
@(private = "file")
push_still_admitted :: proc(c: ^Phone_Conn, r: ^Phone_Request) -> bool {
	when ODIN_TEST do return g_push_test_admitted
	return phone_running() && !sync.atomic_load(&g_phone.stopping) && phone_still_admitted(c, r)
}

// POST /api/push {id, token, sandbox?, name?}
phone_push_register :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok || o == nil {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	id := json_obj_str(o, "id", "")
	token := json_obj_str(o, "token", "")
	if !push_id_valid(id) {
		phone_error(res, 400, "missing id")
		return
	}
	if !push_token_valid(token) {
		phone_error(res, 400, "missing token")
		return
	}
	sandbox := false
	if sv, has := o["sandbox"]; has {
		b, isb := sv.(json.Boolean)
		if !isb {
			phone_error(res, 400, "invalid sandbox")
			return
		}
		sandbox = bool(b)
	}
	sync.mutex_guard(&g_push.mu)
	if !push_still_admitted(c, r) {
		phone_error(res, 401, "pair this phone again")
		return
	}
	push_load_locked()
	next := push_targets_clone(g_push.targets[:])
	push_targets_add(&next, id, token, sandbox, json_obj_str(o, "name", ""), now_unix_ms())
	if !push_commit_locked(&next) {
		phone_error(res, 500, "couldn't save the phone's notification settings")
		return
	}
	phone_ok(res)
}

// DELETE /api/push {id}. Removing one that isn't there is fine: the phone wanted it gone.
phone_push_unregister :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok || o == nil {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	id := json_obj_str(o, "id", "")
	if !push_id_valid(id) {
		phone_error(res, 400, "missing id")
		return
	}
	sync.mutex_guard(&g_push.mu)
	push_load_locked()
	next := push_targets_clone(g_push.targets[:])
	if !push_targets_remove(&next, id) {
		push_targets_clear(&next)
		delete(next)
		phone_ok(res)
		return
	}
	if !push_commit_locked(&next) {
		phone_error(res, 500, "couldn't save the phone's notification settings")
		return
	}
	phone_ok(res)
}

// ── Deciding ─────────────────────────────────────────────────────────────────

push_away :: proc(app_active: bool, idle_s: f64) -> bool {
	return !app_active || idle_s >= PUSH_AWAY_IDLE_S
}

// At most PUSH_RATE_MAX sends per window, then one summary, then nothing until the window clears.
push_rate_take :: proc(r: ^Push_Rate, now: f64, id: string) -> Push_Verdict {
	keep := 0
	for i in 0 ..< r.n {
		if now - r.at[i] >= PUSH_RATE_WINDOW_S do continue
		r.at[keep] = r.at[i]
		r.ids[keep] = r.ids[i]
		r.id_lens[keep] = r.id_lens[i]
		keep += 1
	}
	r.n = keep
	if r.n < PUSH_RATE_MAX {
		r.summarized = false
		r.overflow = 0
		r.at[r.n] = now
		n := copy(r.ids[r.n][:], id)
		r.id_lens[r.n] = n
		r.n += 1
		return .Send
	}
	r.overflow += 1
	if r.summarized do return .Drop
	r.summarized = true
	return .Summary
}

push_rate_first_id :: proc(r: ^Push_Rate) -> string {
	if r.n == 0 do return ""
	return string(r.ids[0][:r.id_lens[0]])
}

// The stateless APNs signer request body. approval_id only when a permission request is waiting.
push_signer_body :: proc(token: string, sandbox: bool, session_id, title, body, approval_id: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"token":`)
	json_write_str(&sb, token)
	strings.write_string(&sb, sandbox ? `,"sandbox":true` : `,"sandbox":false`)
	strings.write_string(&sb, `,"session_id":`)
	json_write_str(&sb, session_id)
	strings.write_string(&sb, `,"title":`)
	json_write_str(&sb, phone_clip(title, PUSH_TITLE_MAX))
	strings.write_string(&sb, `,"body":`)
	json_write_str(&sb, phone_clip(body, PUSH_BODY_MAX))
	if len(approval_id) > 0 {
		strings.write_string(&sb, `,"approval_id":`)
		json_write_str(&sb, approval_id)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// The first permission request a chat is waiting on.
// "<id>@<seq>", so a notification left on the phone can't answer a later request that reuses the id.
push_approval_id :: proc(st: ^Store_State, session_id: string) -> string {
	if st == nil do return ""
	i := store_find_thread(st, session_id)
	if i < 0 do return ""
	th := &st.threads[i]
	if len(th.tool_approvals) == 0 do return ""
	return approval_ref(&th.tool_approvals[0])
}

// Session titles never go out: a chat's can be its opening prompt, a tagged child's the tag text,
// and a terminal's whatever the program put in its title. The lock screen gets the agent and folder.
push_label :: proc(agent, folder: string, allocator := context.temp_allocator) -> string {
	if len(folder) == 0 do return strings.clone(agent, allocator)
	return fmt.aprintf("%s · %s", agent, folder, allocator = allocator)
}

@(private = "file")
push_folder :: proc(path: string) -> string {
	q := strings.trim_right(path, "/")
	if i := strings.last_index_byte(q, '/'); i >= 0 do return q[i + 1:]
	return q
}

// The label for one session of this app: "Claude Code · unriddle", "Terminal · site".
push_session_label :: proc(st: ^Store_State, a: ^Agent_Thread) -> string {
	if td := row_terminal(a); td != nil {
		// The owning project's folder only; a terminal's own cwd can be a private subdirectory.
		return push_label(tui_agent_display_name(td.agent), push_folder(string(a.project_path_buf[:a.project_path_len])))
	}
	i := store_find_thread(st, agent_id(a))
	if i < 0 do return "Diri"
	th := &st.threads[i]
	p := th.last_provider.? or_else .Claude
	// The project's folder, not the chat's cwd (a subdirectory or worktree); none for a chat outside a project.
	folder := ""
	if th.group_idx >= 0 && th.group_idx < len(st.groups) do folder = push_folder(st.groups[th.group_idx].path)
	return push_label(agent_provider_label(p), folder)
}

// What to send for one alert. Empty when nothing should go out.
push_compose :: proc(targets: []Push_Target, rate: ^Push_Rate, away: bool, now: f64, loc: Locale, kind: Alert_Kind, session_id, title, approval_id: string, allocator := context.temp_allocator) -> []Push_Send {
	if kind != .Needs_Input || !away || len(targets) == 0 || len(session_id) == 0 do return nil
	verdict := push_rate_take(rate, now, session_id)
	if verdict == .Drop do return nil
	sid, ttl, aid := session_id, title, approval_id
	if verdict == .Summary {
		sid = push_rate_first_id(rate)
		ttl = alert_summary_title(loc, kind, rate.n + rate.overflow)
		aid = ""
	}
	out := make([]Push_Send, len(targets), allocator)
	for t, i in targets {
		out[i] = Push_Send{
			id    = t.id,
			token = t.token,
			body  = push_signer_body(t.token, t.sandbox, sid, ttl, alert_body(loc, kind), aid, allocator),
		}
	}
	return out
}

// ── Sending ──────────────────────────────────────────────────────────────────

push_endpoint_url :: proc(allocator := context.temp_allocator) -> string {
	base := os.get_env("DIRI_PUSH_URL", context.temp_allocator)
	if len(base) == 0 do base = PUSH_URL_DEFAULT
	return fmt.aprintf("%s/v1/send", strings.trim_right(base, "/"), allocator = allocator)
}

@(private = "file")
Push_Job :: struct {
	url:    cstring,
	body:   string,
	id:     string,
	token:  string,
	status: i32,
}

@(private = "file")
push_job_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	j := cast(^Push_Job)ctx
	resp: [256]u8
	b := transmute([]u8)j.body
	j.status = diri_http_post_json(j.url, nil, nil, raw_data(b), i32(len(b)), raw_data(resp[:]), i32(len(resp)))
}

// Queues a 410 prune for the daemon to persist to phone-push.json.
push_record_410 :: proc(id, token: string) {
	sync.mutex_guard(&g_push.mu)
	_ = push_targets_remove_if_match(&g_push.targets, id, token)
	if len(g_push.pending_prunes) < PUSH_PRUNES_MAX {
		append(&g_push.pending_prunes, Push_Prune{id = strings.clone(id), token = strings.clone(token)})
		sync.atomic_store(&g_push.has_prunes, true)
	}
}

push_prune_op_json :: proc(id, token: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"phone_push_prune","id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"token":`)
	json_write_str(&sb, token)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Called from alerts_tick on the main thread; single atomic check in the common case.
push_flush_prunes :: proc(c: ^Daemon_Client) {
	if c == nil || !sync.atomic_load(&g_push.has_prunes) do return
	sync.mutex_lock(&g_push.mu)
	if len(g_push.pending_prunes) == 0 {
		sync.atomic_store(&g_push.has_prunes, false)
		sync.mutex_unlock(&g_push.mu)
		return
	}
	batch := make([]Push_Prune, len(g_push.pending_prunes), context.temp_allocator)
	copy(batch, g_push.pending_prunes[:])
	clear(&g_push.pending_prunes)
	sync.atomic_store(&g_push.has_prunes, false)
	sync.mutex_unlock(&g_push.mu)

	for &p, i in batch {
		line := push_prune_op_json(p.id, p.token)
		if daemon_client_write_line(c, line) {
			push_prune_destroy(&p)
			continue
		}
		// Daemon disconnected: put remaining prunes back for reconnect.
		sync.mutex_guard(&g_push.mu)
		for &rem in batch[i:] {
			if len(g_push.pending_prunes) < PUSH_PRUNES_MAX {
				append(&g_push.pending_prunes, rem)
			} else {
				push_prune_destroy(&rem)
			}
		}
		if len(g_push.pending_prunes) > 0 do sync.atomic_store(&g_push.has_prunes, true)
		break
	}
}

// 410: APNs said the device token is gone. Remove it in memory and ask the daemon to persist the
// deletion to phone-push.json so it never resurrects on restart.
@(private = "file")
push_job_done :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	j := cast(^Push_Job)ctx
	{
		sync.mutex_guard(&g_push.mu)
		g_push.last_code = j.status
		if j.status >= 200 && j.status < 300 do g_push.sent_ok += 1
		else do g_push.sent_fail += 1
	}
	if j.status == 410 do push_record_410(j.id, j.token)
	delete(j.url)
	delete(j.body)
	delete(j.id)
	delete(j.token)
	free(j)
}

@(private = "file")
push_dispatch :: proc(sends: []Push_Send) {
	url := push_endpoint_url()
	for s in sends {
		j := new(Push_Job)
		j.url = strings.clone_to_cstring(url)
		j.body = strings.clone(s.body)
		j.id = strings.clone(s.id)
		j.token = strings.clone(s.token)
		diri_os_dispatch_async_bg(push_job_work, push_job_done, j)
	}
}

// The switch in phone.json beside the state file. Missing means this Mac never changed it, and
// then the registry (written only while phone access serves) decides.
push_access_on :: proc(state_path: string) -> bool {
	dir := state_path
	if i := strings.last_index_byte(dir, '/'); i >= 0 do dir = dir[:i]
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/phone.json", dir), context.temp_allocator)
	if err != nil do return true
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return false
	o, ok := v.(json.Object)
	return ok && json_obj_bool(o, "enabled", false)
}

// From alerts_tick, for each alert that fired this frame.
push_note :: proc(app: ^App_State, kind: Alert_Kind, session_id, label: string, now: f64, app_active: bool) {
	if kind != .Needs_Input do return
	when ODIN_TEST do return // tests never reach the network
	if !push_access_on(app.client.state_path) do return
	sync.mutex_lock(&g_push.mu)
	push_load_locked()
	if len(g_push.targets) == 0 {
		sync.mutex_unlock(&g_push.mu)
		return
	}
	away := push_away(app_active, diri_os_user_idle_seconds())
	aid := push_approval_id(&app.client.state, session_id)
	sends := push_compose(g_push.targets[:], &g_push.rate, away, now, app.locale, kind, session_id, label, aid)
	sync.mutex_unlock(&g_push.mu)
	if len(sends) > 0 do push_dispatch(sends)
}
