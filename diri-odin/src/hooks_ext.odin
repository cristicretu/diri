package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// EXTENSION / HOOK SEAMS (versioned, additive)
//
// Small, stable lifecycle hook surface persisted in ~/.diri-odin/hooks.json
// (version 1, 0600 atomic write) plus in-process callback seam and low-risk
// CLI/MCP wrapper generators for supported agents.
//
// Events:
//   session.opened, session.turn_finished, session.closed
//   worktree.created, worktree.script_finished
//   team.created, team.handoff, team.completed
//   review.comment_added, review.status_changed
//   artifact.published
// ═════════════════════════════════════════════════════════════════════════════

HOOKS_SCHEMA_VERSION  :: 1
HOOKS_FILE_NAME       :: "hooks.json"
HOOKS_DEFAULT_TIMEOUT :: 5000
HOOKS_MAX_TIMEOUT     :: 30000

Hook_Entry :: struct {
	id:         string,
	name:       string,
	event:      string, // exact or glob (e.g. "team.*", "worktree.created", "*")
	command:    string,
	cwd:        string,
	timeout_ms: int,
	enabled:    bool,
}

Hook_Run_Result :: struct {
	hook_id:     string,
	hook_name:   string,
	event:       string,
	ok:          bool,
	exit_code:   int,
	duration_ms: i64,
	stdout:      string,
	stderr:      string,
}

Ext_Hook_Callback :: #type proc(event: string, payload_json: string, user_data: rawptr)

Ext_Hook_Sub :: struct {
	id:        int,
	pattern:   string,
	fn:        Ext_Hook_Callback,
	user_data: rawptr,
}

Hooks_Store :: struct {
	path:       string,
	loaded:     bool,
	next_seq:   i64,
	entries:    [dynamic]Hook_Entry,
	subs:       [dynamic]Ext_Hook_Sub,
	next_sub_id: int,
}

g_hooks_store: Hooks_Store

hook_entry_destroy :: proc(e: ^Hook_Entry) {
	delete(e.id)
	delete(e.name)
	delete(e.event)
	delete(e.command)
	delete(e.cwd)
	e^ = {}
}

hooks_store_destroy :: proc(s: ^Hooks_Store) {
	delete(s.path)
	for &e in s.entries do hook_entry_destroy(&e)
	delete(s.entries)
	for &sub in s.subs do delete(sub.pattern)
	delete(s.subs)
	s^ = {}
}

hooks_default_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/%s", diri_ensure_data_dir(), HOOKS_FILE_NAME, allocator = allocator)
}

hooks_store_ensure_loaded :: proc(s: ^Hooks_Store) {
	if s.loaded do return
	if len(s.path) == 0 do s.path = hooks_default_path()
	hooks_store_load(s, s.path)
}

hooks_write_entry_json :: proc(sb: ^strings.Builder, e: ^Hook_Entry) {
	strings.write_string(sb, `{"id":`)
	json_write_str(sb, e.id)
	strings.write_string(sb, `,"name":`)
	json_write_str(sb, e.name)
	strings.write_string(sb, `,"event":`)
	json_write_str(sb, e.event)
	strings.write_string(sb, `,"command":`)
	json_write_str(sb, e.command)
	if len(e.cwd) > 0 {
		strings.write_string(sb, `,"cwd":`)
		json_write_str(sb, e.cwd)
	}
	fmt.sbprintf(sb, `,"timeout_ms":%d,"enabled":%v}`, e.timeout_ms, e.enabled)
}

hooks_store_save :: proc(s: ^Hooks_Store) -> bool {
	if len(s.path) == 0 do s.path = hooks_default_path()
	if sl := strings.last_index_byte(s.path, '/'); sl > 0 {
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(s.path[:sl], context.temp_allocator))
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"hooks":[`, HOOKS_SCHEMA_VERSION)
	for &e, i in s.entries {
		if i > 0 do strings.write_byte(&sb, ',')
		hooks_write_entry_json(&sb, &e)
	}
	strings.write_string(&sb, "]}\n")
	payload := strings.to_string(sb)
	bytes := transmute([]u8)payload
	return diri_atomic_write_file(strings.clone_to_cstring(s.path, context.temp_allocator), raw_data(bytes), i32(len(bytes))) == 0
}

hooks_store_load :: proc(s: ^Hooks_Store, path: string) {
	s.loaded = true
	if len(path) == 0 do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	root, is_o := v.(json.Object)
	if !is_o do return
	arr, has_a := root["hooks"].(json.Array)
	if !has_a do return

	for &e in s.entries do hook_entry_destroy(&e)
	clear(&s.entries)
	for item in arr {
		ho := item.(json.Object) or_continue
		id := json_obj_str(ho, "id", "")
		ev := json_obj_str(ho, "event", "")
		cmd := json_obj_str(ho, "command", "")
		if len(id) == 0 || len(ev) == 0 || len(cmd) == 0 do continue
		append(&s.entries, Hook_Entry{
			id         = strings.clone(id),
			name       = strings.clone(json_obj_str(ho, "name", id)),
			event      = strings.clone(ev),
			command    = strings.clone(cmd),
			cwd        = strings.clone(json_obj_str(ho, "cwd", "")),
			timeout_ms = clamp(json_obj_int(ho, "timeout_ms", HOOKS_DEFAULT_TIMEOUT), 500, HOOKS_MAX_TIMEOUT),
			enabled    = json_obj_bool(ho, "enabled", true),
		})
	}
}

hooks_register :: proc(s: ^Hooks_Store, name, event, command, cwd: string, timeout_ms := HOOKS_DEFAULT_TIMEOUT, enabled := true) -> (idx: int, err: string) {
	hooks_store_ensure_loaded(s)
	ev := strings.trim_space(event)
	cmd := strings.trim_space(command)
	if len(ev) == 0 do return -1, "Missing hook event"
	if len(cmd) == 0 do return -1, "Missing hook command"
	nm := strings.trim_space(name)
	if len(nm) == 0 do nm = ev

	s.next_seq += 1
	id := fmt.aprintf("hook-%d-%d", diri_now_unix(), s.next_seq)
	append(&s.entries, Hook_Entry{
		id         = id,
		name       = strings.clone(nm),
		event      = strings.clone(ev),
		command    = strings.clone(cmd),
		cwd        = strings.clone(strings.trim_space(cwd)),
		timeout_ms = clamp(timeout_ms > 0 ? timeout_ms : HOOKS_DEFAULT_TIMEOUT, 500, HOOKS_MAX_TIMEOUT),
		enabled    = enabled,
	})
	_ = hooks_store_save(s)
	return len(s.entries) - 1, ""
}

hooks_remove :: proc(s: ^Hooks_Store, id_or_name: string) -> bool {
	hooks_store_ensure_loaded(s)
	q := strings.trim_space(id_or_name)
	for &e, i in s.entries {
		if e.id == q || strings.equal_fold(e.name, q) {
			hook_entry_destroy(&e)
			ordered_remove(&s.entries, i)
			_ = hooks_store_save(s)
			return true
		}
	}
	return false
}

// Simple glob matching for lifecycle hook events (exact, "*", or "prefix.*").
hooks_event_matches :: proc(pattern, event: string) -> bool {
	p := strings.trim_space(pattern)
	if len(p) == 0 || len(event) == 0 do return false
	if p == "*" || p == event do return true
	if strings.has_suffix(p, "*") {
		return strings.has_prefix(event, p[:len(p) - 1])
	}
	return false
}

// In-process extension callback registration (zero-overhead seam for internal modules & tests).
hooks_ext_subscribe :: proc(s: ^Hooks_Store, pattern: string, fn: Ext_Hook_Callback, user_data: rawptr = nil) -> int {
	if s == nil || fn == nil do return -1
	s.next_sub_id += 1
	id := s.next_sub_id
	append(&s.subs, Ext_Hook_Sub{
		id        = id,
		pattern   = strings.clone(len(pattern) > 0 ? pattern : "*"),
		fn        = fn,
		user_data = user_data,
	})
	return id
}

hooks_ext_unsubscribe :: proc(s: ^Hooks_Store, sub_id: int) {
	if s == nil do return
	for &sub, i in s.subs {
		if sub.id == sub_id {
			delete(sub.pattern)
			ordered_remove(&s.subs, i)
			return
		}
	}
}

// Executes matching shell hooks synchronously and returns per-hook results.
hooks_run_matching :: proc(s: ^Hooks_Store, event, payload_json: string, allocator := context.temp_allocator) -> [dynamic]Hook_Run_Result {
	out := make([dynamic]Hook_Run_Result, 0, 4, allocator)
	if s == nil || len(event) == 0 do return out
	hooks_store_ensure_loaded(s)

	for &e in s.entries {
		if !e.enabled || !hooks_event_matches(e.event, event) do continue
		env := make([dynamic]string, 0, 12, context.temp_allocator)
		for k in ([?]string{"PATH", "HOME", "USER", "SHELL", "LANG", "TMPDIR"}) {
			if v, ok := os.lookup_env(k, context.temp_allocator); ok {
				append(&env, fmt.tprintf("%s=%s", k, v))
			}
		}
		append(&env, fmt.tprintf("DIRI_HOOK_VERSION=%d", HOOKS_SCHEMA_VERSION))
		append(&env, fmt.tprintf("DIRI_HOOK_EVENT=%s", event))
		append(&env, fmt.tprintf("DIRI_HOOK_PAYLOAD=%s", len(payload_json) > 0 ? payload_json : "{}"))

		shell_cmd: [3]string
		when ODIN_OS == .Windows {
			shell_cmd = {"cmd", "/c", e.command}
		} else {
			shell_cmd = {"/bin/sh", "-c", e.command}
		}
		t0 := time.tick_now()
		st, so, se, err := proc_exec(
			os.Process_Desc{
				working_dir = e.cwd,
				command     = shell_cmd[:],
				env         = env[:],
			},
			context.temp_allocator,
		)
		dur := i64(time.duration_milliseconds(time.tick_since(t0)))
		append(&out, Hook_Run_Result{
			hook_id     = strings.clone(e.id, allocator),
			hook_name   = strings.clone(e.name, allocator),
			event       = strings.clone(event, allocator),
			ok          = err == nil && st.exited && st.exit_code == 0,
			exit_code   = err == nil ? st.exit_code : -1,
			duration_ms = dur,
			stdout      = strings.clone(clip_utf8(string(so), 8192), allocator),
			stderr      = strings.clone(clip_utf8(string(se), 4096), allocator),
		})
	}
	return out
}

// Emits an event to in-process subscribers (and persistent hooks outside unit tests).
hooks_ext_emit :: proc(event, payload_json: string) {
	for &sub in g_hooks_store.subs {
		if sub.fn != nil && hooks_event_matches(sub.pattern, event) {
			sub.fn(event, payload_json, sub.user_data)
		}
	}
	when !ODIN_TEST {
		if g_hooks_store.loaded && len(g_hooks_store.entries) > 0 {
			_ = hooks_run_matching(&g_hooks_store, event, payload_json, context.temp_allocator)
		}
	}
}

// ── Agent CLI / MCP wrapper descriptor (low-risk, read-only helper) ──────────

hooks_agent_wrappers_json :: proc(exe_path, sock_path: string, allocator := context.temp_allocator) -> string {
	exe := mcp_resolve_exe_path(exe_path, context.temp_allocator)
	sock := len(sock_path) > 0 ? sock_path : diri_default_sock_path(context.temp_allocator)
	spec := Mcp_Inject_Spec{exe_path = exe, sock_path = sock}

	targets := [?]struct {
		name:   string,
		target: Mcp_Agent_Target,
	}{
		{"claude", .Claude},
		{"codex", .Codex},
		{"gemini", .Agy},
		{"agy", .Agy},
		{"pi", .Pi},
		{"opencode", .OpenCode},
		{"cursor", .Cursor},
	}

	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"cli_version":1,"exe":`, HOOKS_SCHEMA_VERSION)
	json_write_str(&sb, exe)
	strings.write_string(&sb, `,"socket":`)
	json_write_str(&sb, sock)
	strings.write_string(&sb, `,"agents":[`)
	for item, idx in targets {
		if idx > 0 do strings.write_byte(&sb, ',')
		inj := mcp_inject_env_and_args(item.target, spec, false, context.allocator)
		defer mcp_inject_result_destroy(&inj)
		strings.write_string(&sb, `{"agent":`)
		json_write_str(&sb, item.name)
		strings.write_string(&sb, `,"extra_args":[`)
		for a, ai in inj.extra_args {
			if ai > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, a)
		}
		strings.write_string(&sb, `],"env_keys":[`)
		for e, ei in inj.env_vars {
			if ei > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, e.key)
		}
		strings.write_string(&sb, `]}`)
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

// ── Daemon op handler for hooks ──────────────────────────────────────────────

hooks_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> (handled: bool, reply: string) {
	_ = d
	switch op {
	case "hooks_list":
		hooks_store_ensure_loaded(&g_hooks_store)
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":true,"version":%d,"hooks":[`, HOOKS_SCHEMA_VERSION)
		for &e, i in g_hooks_store.entries {
			if i > 0 do strings.write_byte(&sb, ',')
			hooks_write_entry_json(&sb, &e)
		}
		fmt.sbprintf(&sb, `],"count":%d}`, len(g_hooks_store.entries))
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "hooks_register":
		idx, err := hooks_register(
			&g_hooks_store,
			json_obj_str(obj, "name", ""),
			json_obj_str(obj, "event", ""),
			json_obj_str(obj, "command", ""),
			json_obj_str(obj, "cwd", ""),
			json_obj_int(obj, "timeout_ms", HOOKS_DEFAULT_TIMEOUT),
			json_obj_bool(obj, "enabled", true),
		)
		if len(err) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":`)
			json_write_str(&sb, err)
			strings.write_byte(&sb, '}')
			out := strings.to_string(sb)
			if client_fd >= 0 do daemon_send_line(client_fd, out)
			return true, out
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"hook":`)
		hooks_write_entry_json(&sb, &g_hooks_store.entries[idx])
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "hooks_remove":
		id := json_obj_str(obj, "id", "")
		ok := hooks_remove(&g_hooks_store, id)
		out := ok ? fmt.tprintf(`{{"ev":"mcp_result","ok":true,"id":%q}}`, id) : fmt.tprintf(`{{"ev":"mcp_result","ok":false,"error":"No such hook: %s"}}`, id)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "hooks_test":
		ev := json_obj_str(obj, "event", "")
		payload := json_obj_str(obj, "payload", "{}")
		results := hooks_run_matching(&g_hooks_store, ev, payload, context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"event":`)
		json_write_str(&sb, ev)
		strings.write_string(&sb, `,"results":[`)
		for &r, i in results {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"hook_id":`)
			json_write_str(&sb, r.hook_id)
			strings.write_string(&sb, `,"hook_name":`)
			json_write_str(&sb, r.hook_name)
			fmt.sbprintf(&sb, `,"ok":%v,"exit_code":%d,"duration_ms":%d,"stdout":`, r.ok, r.exit_code, r.duration_ms)
			json_write_str(&sb, r.stdout)
			strings.write_string(&sb, `,"stderr":`)
			json_write_str(&sb, r.stderr)
			strings.write_byte(&sb, '}')
		}
		fmt.sbprintf(&sb, `],"count":%d}`, len(results))
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out
	}
	return false, ""
}
