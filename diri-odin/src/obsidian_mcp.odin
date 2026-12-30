package diri

// Local-only Obsidian vault MCP integration (`diri-obsidian` helper binary).
//
// Reads and edits local markdown vaults directly on this computer with strict vault-root
// confinement (rejecting `..`, absolute escapes, symlink escapes, and writes to `.obsidian/`
// or `.git/`).
//
// Write and delete tools (`create_note`, `append_note`, `patch_note`, `delete_note`) are gated
// in the MCP gateway by the calling session's permission mode:
//   - Untainted Full access: writes and deletes execute directly.
//   - Untainted Auto_Edit:   writes execute directly; `delete_note` prompts.
//   - Ask / Auto / tainted external-event / unknown sessions: all writes and deletes prompt
//     for confirmation via `mcpx_ask.odin` after `diri/resolve_path` canonicalizes and binds
//     the exact vault-relative path.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

OBSIDIAN_PRESET_KEY :: "obsidian"
OBSIDIAN_BINARY_NAME :: "diri-obsidian" when ODIN_OS != .Windows else "diri-obsidian.exe"

// ── Binary discovery & vault helpers ─────────────────────────────────────────

@(private = "file")
obs_is_executable :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	st, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	if st.type != .Regular do return false
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		mode := transmute(u32)st.mode
		return (mode & 0o111) != 0
	} else {
		return true
	}
}

obsidian_helper_path :: proc(allocator := context.temp_allocator) -> (string, bool) {
	if env_bin := os.get_env("DIRI_OBSIDIAN_BIN", context.temp_allocator); len(env_bin) > 0 {
		if obs_is_executable(env_bin) do return strings.clone(env_bin, allocator), true
	}
	exe_buf: [4096]u8
	if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
		exe := string(exe_buf[:n])
		if slash := strings.last_index_any(exe, "/\\"); slash > 0 {
			exe_dir := exe[:slash]
			bundled := [2]string{
				fmt.tprintf("%s/obsidian/%s", exe_dir, OBSIDIAN_BINARY_NAME),
				fmt.tprintf("%s/../Resources/obsidian/%s", exe_dir, OBSIDIAN_BINARY_NAME),
			}
			for cand in bundled {
				if obs_is_executable(cand) do return strings.clone(cand, allocator), true
			}
		}
	}
	for rel in ([2]string{
		fmt.tprintf("build/obsidian/%s", OBSIDIAN_BINARY_NAME),
		fmt.tprintf("diri-odin/build/obsidian/%s", OBSIDIAN_BINARY_NAME),
	}) {
		if obs_is_executable(rel) do return strings.clone(rel, allocator), true
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		cand := fmt.tprintf("%s/.diri-odin/bin/%s", home, OBSIDIAN_BINARY_NAME)
		if obs_is_executable(cand) do return strings.clone(cand, allocator), true
	}
	return "", false
}

obsidian_is_preset_server :: proc(s: ^Mcpx_Server) -> bool {
	return s != nil && s.preset == OBSIDIAN_PRESET_KEY
}

obsidian_is_write_tool :: proc(tool: string) -> bool {
	switch tool {
	case "create_note", "append_note", "patch_note":
		return true
	}
	return false
}

obsidian_is_delete_tool :: proc(tool: string) -> bool {
	return tool == "delete_note"
}

obsidian_is_gated_tool :: proc(tool: string) -> bool {
	return obsidian_is_write_tool(tool) || obsidian_is_delete_tool(tool)
}

obsidian_expand_tilde :: proc(raw: string, allocator := context.temp_allocator) -> string {
	p := strings.trim_space(raw)
	if len(p) == 0 do return ""
	if p == "~" || strings.has_prefix(p, "~/") || strings.has_prefix(p, "~\\") {
		home := os.get_env("HOME", context.temp_allocator)
		when ODIN_OS == .Windows {
			if len(home) == 0 do home = os.get_env("USERPROFILE", context.temp_allocator)
		}
		if len(home) > 0 {
			rest := len(p) > 1 ? p[1:] : ""
			return strings.concatenate({strings.trim_right(home, "/\\"), rest}, allocator)
		}
	}
	return strings.clone(p, allocator)
}

// Extracts the vault folder path from `server.args` (stored as `["--vault", "<path>"]`).
obsidian_vault_path_from_args :: proc(args: []string, allocator := context.temp_allocator) -> string {
	for i := 0; i < len(args); i += 1 {
		a := strings.trim_space(args[i])
		if a == "--vault" && i + 1 < len(args) {
			return obsidian_expand_tilde(args[i + 1], allocator)
		}
		if strings.has_prefix(a, "--vault=") {
			return obsidian_expand_tilde(a[len("--vault="):], allocator)
		}
	}
	if len(args) == 1 && len(args[0]) > 0 && !strings.has_prefix(strings.trim_space(args[0]), "-") {
		return obsidian_expand_tilde(args[0], allocator)
	}
	return ""
}

obsidian_vault_valid :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	st, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	return st.type == .Directory
}

// Locates Obsidian's local `obsidian.json` configuration file on macOS, Linux, and Windows.
obsidian_config_json_path :: proc(allocator := context.temp_allocator) -> string {
	if env_cfg := strings.trim_space(os.get_env("DIRI_OBSIDIAN_CONFIG", context.temp_allocator)); len(env_cfg) > 0 {
		return strings.clone(env_cfg, allocator)
	}
	when ODIN_OS == .Darwin {
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) == 0 do return ""
		return fmt.aprintf("%s/Library/Application Support/obsidian/obsidian.json", strings.trim_right(home, "/"), allocator = allocator)
	} else when ODIN_OS == .Windows {
		if appdata := os.get_env("APPDATA", context.temp_allocator); len(appdata) > 0 {
			return fmt.aprintf("%s\\obsidian\\obsidian.json", strings.trim_right(appdata, "/\\"), allocator = allocator)
		}
		if prof := os.get_env("USERPROFILE", context.temp_allocator); len(prof) > 0 {
			return fmt.aprintf("%s\\AppData\\Roaming\\obsidian\\obsidian.json", strings.trim_right(prof, "/\\"), allocator = allocator)
		}
		return ""
	} else {
		if xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator); len(xdg) > 0 {
			return fmt.aprintf("%s/obsidian/obsidian.json", strings.trim_right(xdg, "/"), allocator = allocator)
		}
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) == 0 do return ""
		return fmt.aprintf("%s/.config/obsidian/obsidian.json", strings.trim_right(home, "/"), allocator = allocator)
	}
}

// Reads Obsidian's local `obsidian.json` (if present) and returns the first open (or most recent)
// existing vault folder so the inline vault form pre-fills immediately.
obsidian_discover_first_vault :: proc(allocator := context.temp_allocator) -> (name, path: string, ok: bool) {
	cfg_path := obsidian_config_json_path(context.temp_allocator)
	if len(cfg_path) == 0 do return "", "", false
	data, err := os.read_entire_file_from_path(cfg_path, context.temp_allocator)
	if err != nil do return "", "", false
	v, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return "", "", false
	root, is_root := v.(json.Object)
	if !is_root do return "", "", false
	vaults, has_v := root["vaults"].(json.Object)
	if !has_v do return "", "", false

	best_path := ""
	best_open := false
	best_ts := i64(-1)
	for _, entry_v in vaults {
		eo, is_eo := entry_v.(json.Object)
		if !is_eo do continue
		vp := obsidian_expand_tilde(json_obj_str(eo, "path"), context.temp_allocator)
		if !obsidian_vault_valid(vp) do continue
		is_open := json_obj_bool(eo, "open")
		ts := json_obj_i64(eo, "ts", 0)
		better := len(best_path) == 0 ||
			(is_open && !best_open) ||
			(is_open == best_open && ts > best_ts)
		if better {
			best_path = vp
			best_open = is_open
			best_ts = ts
		}
	}
	if len(best_path) == 0 do return "", "", false
	trimmed := strings.trim_right(best_path, "/\\")
	base := trimmed
	if slash := strings.last_index_any(trimmed, "/\\"); slash >= 0 && slash + 1 < len(trimmed) {
		base = trimmed[slash + 1:]
	}
	return strings.clone(base, allocator), strings.clone(best_path, allocator), true
}

// ── Permission-mode-aware write & delete gating ──────────────────────────────

Obsidian_Write_Gate :: struct {
	mu:         sync.Mutex,
	refs:       int,
	done:       sync.Sema,
	resolved:   bool,
	allowed:    bool,
	is_delete:  bool,
	reason:     string, // heap
	session:    string, // heap
	vault_name: string, // heap: server display name (falling back to vault folder basename)
	path:       string, // heap: resolved canonical vault-relative path
	action:     string, // heap: "create" | "overwrite" | "append" | "patch" | "delete" | "delete_permanent"
	preview:    string, // heap
}

@(private = "file")
g_obs_gate_mu: sync.Mutex
@(private = "file")
g_obs_gates: [dynamic]^Obsidian_Write_Gate

obs_gate_release :: proc(g: ^Obsidian_Write_Gate) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g.mu)
	g.refs -= 1
	dead := g.refs <= 0
	sync.mutex_unlock(&g.mu)
	if dead {
		delete(g.reason)
		delete(g.session)
		delete(g.vault_name)
		delete(g.path)
		delete(g.action)
		delete(g.preview)
		free(g)
	}
}

obs_gate_finish :: proc(g: ^Obsidian_Write_Gate, allowed: bool, reason := "") {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g.mu)
	if !g.resolved {
		g.resolved = true
		g.allowed = allowed
		if len(reason) > 0 do replace_str(&g.reason, reason)
		sync.sema_post(&g.done)
	}
	sync.mutex_unlock(&g.mu)
}

// Resolves and validates a target note path through `diri-obsidian` (`diri/resolve_path`) BEFORE
// prompting so path escapes, symlink escapes, and protected-directory writes fail immediately and
// user approval is bound to the exact canonical vault-relative path.
obsidian_resolve_path :: proc(
	up: ^Mcpx_Up,
	tool, raw_path: string,
	allocator := context.temp_allocator,
) -> (rel_path, vault_name, err_msg: string, exists, ok: bool) {
	raw := strings.trim_space(raw_path)
	if len(raw) == 0 do return "", "", strings.clone("path is required", allocator), false, false

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"tool":`)
	json_write_str(&sb, tool)
	strings.write_string(&sb, `,"path":`)
	json_write_str(&sb, raw)
	strings.write_byte(&sb, '}')
	resp, merr, detail := mcpx_up_request(up, "diri/resolve_path", strings.to_string(sb), timeout_ms = 5000)
	defer delete(resp, runtime.heap_allocator())
	if merr != .None {
		return "", "", strings.clone(len(detail) > 0 ? detail : "Could not reach Obsidian helper to validate path.", allocator), false, false
	}

	v, perr := json.parse(transmute([]u8)resp, parse_integers = true, allocator = context.temp_allocator)
	ro, is_obj := v.(json.Object)
	if perr != .None || !is_obj {
		return "", "", strings.clone("Invalid path resolution response from Obsidian helper.", allocator), false, false
	}
	if eo, has_err := ro["error"].(json.Object); has_err {
		msg := json_obj_str(eo, "message", "Invalid Obsidian note path.")
		return "", "", strings.clone(msg, allocator), false, false
	}
	res, has_res := ro["result"].(json.Object)
	if !has_res {
		return "", "", strings.clone("Could not resolve Obsidian note path.", allocator), false, false
	}
	resolved := strings.trim_space(json_obj_str(res, "path"))
	if len(resolved) == 0 {
		return "", "", strings.clone("Could not resolve Obsidian note path.", allocator), false, false
	}
	vault := strings.trim_space(json_obj_str(res, "vault"))
	return strings.clone(resolved, allocator), strings.clone(vault, allocator), "", json_obj_bool(res, "exists"), true
}

@(private = "file")
obs_rewrite_tool_params_path :: proc(tool: string, args: json.Object, resolved_path: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"name":`)
	json_write_str(&sb, tool)
	strings.write_string(&sb, `,"arguments":{"path":`)
	json_write_str(&sb, resolved_path)
	for k, _ in args {
		if k == "path" do continue
		raw_val := mcpx_raw(args, k)
		if len(raw_val) == 0 do continue
		strings.write_byte(&sb, ',')
		json_write_str(&sb, k)
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, raw_val)
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
obs_write_preview :: proc(tool: string, args: json.Object, exists: bool) -> (action, preview: string) {
	switch tool {
	case "create_note":
		action = exists ? "overwrite" : "create"
		preview = strings.trim_space(json_obj_str(args, "content"))
	case "append_note":
		action = "append"
		hd := strings.trim_space(json_obj_str(args, "heading"))
		content := strings.trim_space(json_obj_str(args, "content"))
		preview = len(hd) > 0 ? fmt.tprintf("%s\n%s", hd, content) : content
	case "patch_note":
		action = "patch"
		find_t := json_obj_str(args, "find_text")
		repl_t := json_obj_str(args, "replace_text")
		preview = fmt.tprintf("Replace: %s\nWith: %s", find_t, repl_t)
	case "delete_note":
		if json_obj_bool(args, "permanent") {
			action = "delete_permanent"
			preview = "Permanently deletes this note from disk."
		} else {
			action = "delete"
			preview = "Moves this note to the vault's .trash folder."
		}
	}
	if len(preview) > 500 do preview = fmt.tprintf("%s…", preview[:500])
	return
}

// Picks the clearest vault label for write/delete confirmation dialogs: prefers a custom
// MCP server display name (e.g. "Obsidian Work", "Personal"), falling back to the vault folder
// basename when the server kept the generic default name "Obsidian" or has no name.
obs_vault_display_name :: proc(srv_name, resolved_vault, vault_path: string, allocator := context.temp_allocator) -> string {
	sn := strings.trim_space(srv_name)
	rv := strings.trim_space(resolved_vault)
	if len(rv) == 0 && len(vault_path) > 0 {
		trimmed := strings.trim_right(strings.trim_space(vault_path), "/\\")
		if slash := strings.last_index_any(trimmed, "/\\"); slash >= 0 && slash + 1 < len(trimmed) {
			rv = trimmed[slash + 1:]
		} else {
			rv = trimmed
		}
	}
	if len(sn) > 0 && !strings.equal_fold(sn, "Obsidian") {
		return strings.clone(sn, allocator)
	}
	if len(rv) > 0 {
		return strings.clone(rv, allocator)
	}
	return strings.clone(sn, allocator)
}

// Called from a gateway thread before forwarding an Obsidian write or delete tool upstream.
// Resolves and validates the canonical vault-relative path via `diri/resolve_path`, prompts when
// required by session permission mode, and returns rewritten `tools/call` params bound to that path.
obsidian_gate_tool_call :: proc(
	session, server_id, tool: string,
	args: json.Object,
	raw_params: string,
) -> (allowed: bool, rewritten_params: string, reason: string) {
	if !obsidian_is_gated_tool(tool) do return true, raw_params, ""
	is_obs := false
	srv_name := ""
	srv_vault_path := ""
	sync.mutex_lock(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && obsidian_is_preset_server(srv) {
		is_obs = true
		srv_name = strings.clone(srv.name, context.temp_allocator)
		srv_vault_path = obsidian_vault_path_from_args(srv.args[:], context.temp_allocator)
	}
	sync.mutex_unlock(&g_mcpx.mu)
	if !is_obs do return true, raw_params, ""

	if g_mcpx.main_w <= 0 do return false, "", "Diri daemon is unavailable to verify Obsidian write permission."

	raw_path := json_obj_str(args, "path")
	resolved_path, resolved_vault, resolve_err, exists, ok_res := obsidian_resolve_path(mcpx_up_for(server_id), tool, raw_path)
	if !ok_res do return false, "", resolve_err

	if tool == "create_note" && exists && !json_obj_bool(args, "overwrite") {
		return false, "", fmt.tprintf("note already exists: %s (pass overwrite: true to replace it)", resolved_path)
	}

	bound_params := obs_rewrite_tool_params_path(tool, args, resolved_path)
	act, prev := obs_write_preview(tool, args, exists)
	is_del := obsidian_is_delete_tool(tool)
	vault_label := obs_vault_display_name(srv_name, resolved_vault, srv_vault_path, context.temp_allocator)

	context.allocator = runtime.heap_allocator()
	g := new(Obsidian_Write_Gate)
	g.refs = 2 // gateway + daemon queue
	g.is_delete = is_del
	g.session = strings.clone(session)
	g.vault_name = strings.clone(vault_label)
	g.path = strings.clone(resolved_path)
	g.action = strings.clone(act)
	g.preview = strings.clone(prev)

	sync.mutex_lock(&g_obs_gate_mu)
	append(&g_obs_gates, g)
	sync.mutex_unlock(&g_obs_gate_mu)
	phone_wake_fd(g_mcpx.main_w)

	waited := sync.sema_wait_with_timeout(&g.done, MCPX_ASK_WAIT_MS * time.Millisecond)
	sync.mutex_lock(&g.mu)
	ok := waited && g.resolved && g.allowed
	why := strings.clone(g.reason, context.temp_allocator)
	if !waited && !g.resolved {
		g.resolved = true
		why = "Timed out waiting for confirmation in Diri."
	}
	sync.mutex_unlock(&g.mu)
	obs_gate_release(g)
	if !ok && len(why) == 0 do why = "Cancelled by the user."
	return ok, ok ? bound_params : "", why
}

// Effective permission decision for an Obsidian mutation on the daemon thread:
//   - Untainted Full:      writes and deletes execute directly
//   - Untainted Auto_Edit: writes execute directly; deletes still prompt
//   - Ask / Auto / tainted / unknown: all writes and deletes prompt
obsidian_session_needs_approval :: proc(d: ^Daemon, session: string, is_delete: bool) -> bool {
	if d == nil do return true
	if ti := store_find_thread(&d.state, session); ti >= 0 {
		th := &d.state.threads[ti]
		if len(th.taint_source) > 0 do return true
		prov := model_spec_by_id(th.model_id).provider
		eff := perm_mode_effective(prov, perm_mode_for_thread(&d.state, th))
		if eff == .Full do return false
		if eff == .Auto_Edit do return is_delete
		return true
	}
	return true
}

// ── Incoming Obsidian events queue (MCP reader thread → daemon loop) ─────────

@(private = "file")
Obs_Incoming_Event :: struct {
	server_id: string,
	raw_json:  string,
}

@(private = "file")
g_obs_ev_mu: sync.Mutex
@(private = "file")
g_obs_ev_queue: [dynamic]Obs_Incoming_Event

obsidian_enqueue_incoming_event :: proc(server_id, params_json: string) {
	if len(params_json) == 0 do return
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_obs_ev_mu)
	if len(g_obs_ev_queue) < 256 {
		append(&g_obs_ev_queue, Obs_Incoming_Event{
			server_id = strings.clone(server_id),
			raw_json  = strings.clone(params_json),
		})
	}
	sync.mutex_unlock(&g_obs_ev_mu)
	if g_mcpx.main_w > 0 do phone_wake_fd(g_mcpx.main_w)
}

// Called from mcpx_daemon_tick on the daemon thread.
obsidian_daemon_tick :: proc(d: ^Daemon) {
	context.allocator = runtime.heap_allocator()

	// 1. Process pending Obsidian write/delete permission checks.
	for {
		sync.mutex_lock(&g_obs_gate_mu)
		if len(g_obs_gates) == 0 {
			sync.mutex_unlock(&g_obs_gate_mu)
			break
		}
		g := g_obs_gates[0]
		ordered_remove(&g_obs_gates, 0)
		sync.mutex_unlock(&g_obs_gate_mu)

		if !obsidian_session_needs_approval(d, g.session, g.is_delete) {
			obs_gate_finish(g, true)
			obs_gate_release(g)
			continue
		}
		mcpx_ask_queue_obsidian_write(d, g)
	}

	// 2. Drain incoming Obsidian vault events into the reactive Events engine.
	for {
		sync.mutex_lock(&g_obs_ev_mu)
		if len(g_obs_ev_queue) == 0 {
			sync.mutex_unlock(&g_obs_ev_mu)
			break
		}
		ev := g_obs_ev_queue[0]
		ordered_remove(&g_obs_ev_queue, 0)
		sync.mutex_unlock(&g_obs_ev_mu)
		events_ingest_obsidian_json(d, ev.server_id, ev.raw_json)
		delete(ev.server_id)
		delete(ev.raw_json)
	}
}

g_obs_events_listening: bool

obsidian_has_active_events :: proc() -> bool {
	return sync.atomic_load(&g_obs_events_listening)
}

obsidian_set_events_listening :: proc(on: bool) {
	sync.atomic_store(&g_obs_events_listening, on)
}

// Look up slug and display name for an Obsidian MCP server ID.
obsidian_server_meta :: proc(server_id: string, allocator := context.temp_allocator) -> (slug, name: string, ok: bool) {
	if len(server_id) == 0 do return "", "", false
	sync.mutex_guard(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && obsidian_is_preset_server(srv) {
		return strings.clone(srv.slug, allocator), strings.clone(srv.name, allocator), true
	}
	return "", "", false
}

// List all enabled Obsidian MCP server IDs that have a valid vault directory configured.
obsidian_list_configured_server_ids :: proc(allocator := context.temp_allocator) -> []string {
	Entry :: struct {
		id, vault: string,
	}
	sync.mutex_lock(&g_mcpx.mu)
	entries := make([dynamic]Entry, 0, 4, context.temp_allocator)
	for &srv in g_mcpx.cfg.servers {
		if srv.enabled && obsidian_is_preset_server(&srv) {
			append(&entries, Entry{
				id    = strings.clone(srv.id, context.temp_allocator),
				vault = obsidian_vault_path_from_args(srv.args[:], context.temp_allocator),
			})
		}
	}
	sync.mutex_unlock(&g_mcpx.mu)
	out := make([dynamic]string, 0, len(entries), allocator)
	for e in entries {
		if obsidian_vault_valid(e.vault) do append(&out, strings.clone(e.id, allocator))
	}
	return out[:]
}

// Find the first enabled Obsidian MCP server ID with a valid vault directory (for Events status).
obsidian_find_configured_server_id :: proc(allocator := context.temp_allocator) -> (string, bool) {
	ids := obsidian_list_configured_server_ids(context.temp_allocator)
	if len(ids) == 0 do return "", false
	return strings.clone(ids[0], allocator), true
}
