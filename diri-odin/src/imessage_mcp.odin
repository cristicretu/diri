package diri

// Local-only macOS iMessage MCP integration (`diri-imessage` helper binary).
//
// Reads `~/Library/Messages/chat.db` strictly read-only (`mode=ro`) and sends
// via `Messages.app` (`osascript` with `on run argv`, never interpolating inputs).
//
// Outgoing sends (`send_message`, `send_file`) are gated in the MCP gateway by
// the calling session's permission mode: untainted Full access sends directly;
// Ask / Auto / Auto_Edit / tainted sessions pause for a native Send / Cancel
// confirmation dialog via `mcpx_ask.odin`, bound to the resolved chat/handle ID.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

IMESSAGE_PRESET_KEY :: "imessage"
IMESSAGE_BINARY_NAME :: "diri-imessage"

// ── Binary discovery ─────────────────────────────────────────────────────────

@(private = "file")
im_is_executable :: proc(path: string) -> bool {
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

imessage_helper_path :: proc(allocator := context.temp_allocator) -> (string, bool) {
	if env_bin := os.get_env("DIRI_IMESSAGE_BIN", context.temp_allocator); len(env_bin) > 0 {
		if im_is_executable(env_bin) do return strings.clone(env_bin, allocator), true
	}
	exe_buf: [4096]u8
	if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
		exe := string(exe_buf[:n])
		if slash := strings.last_index_any(exe, "/\\"); slash > 0 {
			exe_dir := exe[:slash]
			bundled := [2]string{
				fmt.tprintf("%s/imessage/%s", exe_dir, IMESSAGE_BINARY_NAME),
				fmt.tprintf("%s/../Resources/imessage/%s", exe_dir, IMESSAGE_BINARY_NAME),
			}
			for cand in bundled {
				if im_is_executable(cand) do return strings.clone(cand, allocator), true
			}
		}
	}
	for rel in ([2]string{
		fmt.tprintf("build/imessage/%s", IMESSAGE_BINARY_NAME),
		fmt.tprintf("diri-odin/build/imessage/%s", IMESSAGE_BINARY_NAME),
	}) {
		if im_is_executable(rel) do return strings.clone(rel, allocator), true
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		cand := fmt.tprintf("%s/.diri-odin/bin/%s", home, IMESSAGE_BINARY_NAME)
		if im_is_executable(cand) do return strings.clone(cand, allocator), true
	}
	return "", false
}

imessage_is_preset_server :: proc(s: ^Mcpx_Server) -> bool {
	return s != nil && s.preset == IMESSAGE_PRESET_KEY
}

imessage_is_send_tool :: proc(tool: string) -> bool {
	switch tool {
	case "send_message", "send_file":
		return true
	}
	return false
}

// ── Permission-mode-aware send gating ────────────────────────────────────────

@(private = "file")
g_im_gate_mu: sync.Mutex
@(private = "file")
g_im_gates: [dynamic]^Mcpx_Send_Gate

@(private = "file")
im_truncate_utf8 :: proc(s: string, max_bytes: int) -> string {
	if len(s) <= max_bytes do return s
	cut := max_bytes
	for cut > 0 && (s[cut] & 0xC0) == 0x80 do cut -= 1
	return fmt.tprintf("%s…", s[:cut])
}

@(private = "file")
im_send_preview :: proc(tool: string, args: json.Object, resolved_recipient: string) -> (recipient, action, preview: string) {
	recipient = resolved_recipient
	if len(recipient) == 0 do recipient = json_obj_str(args, "recipient")
	switch tool {
	case "send_file":
		action = "file"
		fp := json_obj_str(args, "file_path")
		cap := strings.trim_space(json_obj_str(args, "caption"))
		preview = len(cap) > 0 ? fmt.tprintf("%s — %s", fp, cap) : fp
	case:
		action = "message"
		preview = json_obj_str(args, "text")
	}
	preview = im_truncate_utf8(preview, 500)
	return
}

// Resolves an iMessage recipient name, phone number, email, or chat GUID through the
// running helper so ambiguous names fail BEFORE prompting and the user's approval is
// bound to the exact resolved identifier.
imessage_resolve_send_recipient :: proc(
	up: ^Mcpx_Up,
	raw_recipient: string,
	allocator := context.temp_allocator,
) -> (id, label, err_msg: string, ok: bool) {
	raw := strings.trim_space(raw_recipient)
	if len(raw) == 0 do return "", "", strings.clone("recipient is required", allocator), false

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"recipient":`)
	json_write_str(&sb, raw)
	strings.write_byte(&sb, '}')
	resp, merr, detail := mcpx_up_request(up, "diri/resolve_recipient", strings.to_string(sb), timeout_ms = 5000)
	defer delete(resp, runtime.heap_allocator())
	if merr != .None {
		return "", "", strings.clone(len(detail) > 0 ? detail : "Could not reach iMessage helper to resolve recipient.", allocator), false
	}

	v, perr := json.parse(transmute([]u8)resp, parse_integers = true, allocator = context.temp_allocator)
	ro, is_obj := v.(json.Object)
	if perr != .None || !is_obj {
		return "", "", strings.clone("Invalid recipient resolution response from iMessage helper.", allocator), false
	}
	if eo, has_err := ro["error"].(json.Object); has_err {
		code := json_obj_int(eo, "code")
		if code == -32601 && strings.contains(raw, ";") {
			return strings.clone(raw, allocator), strings.clone(raw, allocator), "", true
		}
		msg := json_obj_str(eo, "message", "Could not resolve iMessage recipient.")
		return "", "", strings.clone(msg, allocator), false
	}
	res, has_res := ro["result"].(json.Object)
	if !has_res {
		return "", "", strings.clone("Could not resolve iMessage recipient.", allocator), false
	}
	resolved_id := strings.trim_space(json_obj_str(res, "id"))
	if len(resolved_id) == 0 {
		return "", "", strings.clone("Could not resolve iMessage recipient.", allocator), false
	}
	display := strings.trim_space(json_obj_str(res, "display_name"))
	lbl := (len(display) > 0 && display != resolved_id) ? fmt.tprintf("%s (%s)", display, resolved_id) : resolved_id
	return strings.clone(resolved_id, allocator), strings.clone(lbl, allocator), "", true
}

@(private = "file")
im_rewrite_tool_params_recipient :: proc(tool: string, args: json.Object, resolved_id: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"name":`)
	json_write_str(&sb, tool)
	strings.write_string(&sb, `,"arguments":{"recipient":`)
	json_write_str(&sb, resolved_id)
	for k, _ in args {
		if k == "recipient" do continue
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

// Called from a gateway thread before forwarding an iMessage write tool upstream.
// Resolves the recipient to an exact chat GUID / handle, prompts when required by
// session permission mode, and returns rewritten `tools/call` params bound to that ID.
imessage_gate_tool_call :: proc(
	session, server_id, tool: string,
	args: json.Object,
	raw_params: string,
) -> (allowed: bool, rewritten_params: string, reason: string) {
	if !imessage_is_send_tool(tool) do return true, raw_params, ""
	is_im := false
	sync.mutex_lock(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && imessage_is_preset_server(srv) do is_im = true
	sync.mutex_unlock(&g_mcpx.mu)
	if !is_im do return true, raw_params, ""

	if g_mcpx.main_w <= 0 do return false, "", "Diri daemon is unavailable to verify iMessage send permission."

	raw_rec := json_obj_str(args, "recipient")
	resolved_id, resolved_label, resolve_err, ok_res := imessage_resolve_send_recipient(mcpx_up_for(server_id), raw_rec)
	if !ok_res do return false, "", resolve_err

	bound_params := im_rewrite_tool_params_recipient(tool, args, resolved_id)
	rec, act, prev := im_send_preview(tool, args, resolved_label)
	context.allocator = runtime.heap_allocator()
	g := new(Mcpx_Send_Gate)
	g.refs = 2 // gateway + daemon queue
	g.session = strings.clone(session)
	g.recipient = strings.clone(rec)
	g.action = strings.clone(act)
	g.preview = strings.clone(prev)

	sync.mutex_lock(&g_im_gate_mu)
	append(&g_im_gates, g)
	sync.mutex_unlock(&g_im_gate_mu)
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
	mcpx_send_gate_release(g)
	if !ok && len(why) == 0 do why = "Cancelled by the user."
	return ok, ok ? bound_params : "", why
}

// Effective permission decision for a session on the daemon thread.
imessage_session_needs_approval :: proc(d: ^Daemon, session: string) -> bool {
	if d == nil do return true
	if ti := store_find_thread(&d.state, session); ti >= 0 {
		th := &d.state.threads[ti]
		if len(th.taint_source) > 0 do return true // untrusted external event always asks
		prov := model_spec_by_id(th.model_id).provider
		eff := perm_mode_effective(prov, perm_mode_for_thread(&d.state, th))
		return eff != .Full
	}
	return true
}

// ── Incoming iMessage events queue (MCP reader thread → daemon loop) ─────────

@(private = "file")
Im_Incoming_Event :: struct {
	server_id: string,
	raw_json:  string,
}

@(private = "file")
g_im_ev_mu: sync.Mutex
@(private = "file")
g_im_ev_queue: [dynamic]Im_Incoming_Event

imessage_enqueue_incoming_event :: proc(server_id, params_json: string) {
	if len(params_json) == 0 do return
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_im_ev_mu)
	if len(g_im_ev_queue) < 256 {
		append(&g_im_ev_queue, Im_Incoming_Event{
			server_id = strings.clone(server_id),
			raw_json  = strings.clone(params_json),
		})
	}
	sync.mutex_unlock(&g_im_ev_mu)
	if g_mcpx.main_w > 0 do phone_wake_fd(g_mcpx.main_w)
}

// Called from mcpx_daemon_tick on the daemon thread.
imessage_daemon_tick :: proc(d: ^Daemon) {
	context.allocator = runtime.heap_allocator()

	// 1. Process pending iMessage send permission checks.
	for {
		sync.mutex_lock(&g_im_gate_mu)
		if len(g_im_gates) == 0 {
			sync.mutex_unlock(&g_im_gate_mu)
			break
		}
		g := g_im_gates[0]
		ordered_remove(&g_im_gates, 0)
		sync.mutex_unlock(&g_im_gate_mu)

		if !imessage_session_needs_approval(d, g.session) {
			mcpx_send_gate_finish(g, true)
			mcpx_send_gate_release(g)
			continue
		}
		mcpx_ask_queue_send(d, "imessage_send", g)
	}

	// 2. Drain incoming iMessage events into the reactive Events engine.
	for {
		sync.mutex_lock(&g_im_ev_mu)
		if len(g_im_ev_queue) == 0 {
			sync.mutex_unlock(&g_im_ev_mu)
			break
		}
		ev := g_im_ev_queue[0]
		ordered_remove(&g_im_ev_queue, 0)
		sync.mutex_unlock(&g_im_ev_mu)
		events_ingest_imessage_json(d, ev.server_id, ev.raw_json)
		delete(ev.server_id)
		delete(ev.raw_json)
	}
}

// True if any enabled Events source of kind .iMessage is active (spawns helper with --emit-events & keeps it alive).
imessage_has_active_events :: proc() -> bool {
	return sync.atomic_load(&g_im_events_listening)
}

imessage_set_events_listening :: proc(on: bool) -> (changed: bool) {
	prev := sync.atomic_exchange(&g_im_events_listening, on)
	return prev != on
}

g_im_events_listening: bool

// Look up slug and display name for an iMessage MCP server ID.
imessage_server_meta :: proc(server_id: string, allocator := context.temp_allocator) -> (slug, name: string, ok: bool) {
	if len(server_id) == 0 do return "", "", false
	sync.mutex_guard(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && imessage_is_preset_server(srv) {
		return strings.clone(srv.slug, allocator), strings.clone(srv.name, allocator), true
	}
	return "", "", false
}

// List all enabled iMessage MCP server IDs.
imessage_list_enabled_server_ids :: proc(allocator := context.temp_allocator) -> []string {
	sync.mutex_guard(&g_mcpx.mu)
	out := make([dynamic]string, 0, 4, allocator)
	for &srv in g_mcpx.cfg.servers {
		if srv.enabled && imessage_is_preset_server(&srv) {
			append(&out, strings.clone(srv.id, allocator))
		}
	}
	return out[:]
}

// Find the first enabled iMessage MCP server ID (for status display).
imessage_find_enabled_server_id :: proc(allocator := context.temp_allocator) -> (string, bool) {
	ids := imessage_list_enabled_server_ids(context.temp_allocator)
	if len(ids) == 0 do return "", false
	return strings.clone(ids[0], allocator), true
}

// Resolve an iMessage MCP server ID for an outbound Events reply.
// Matches an explicit server ID, slug, or display name first; fails closed if multiple
// iMessage servers exist and the hint doesn't uniquely identify one.
imessage_resolve_server_id :: proc(hint: string, allocator := context.temp_allocator) -> (id: string, ok: bool, err_msg: string) {
	Im_Entry :: struct {
		id, slug, name: string,
		enabled:        bool,
	}
	sync.mutex_lock(&g_mcpx.mu)
	entries := make([dynamic]Im_Entry, 0, 4, context.temp_allocator)
	for &srv in g_mcpx.cfg.servers {
		if imessage_is_preset_server(&srv) {
			append(&entries, Im_Entry{
				id      = strings.clone(srv.id, context.temp_allocator),
				slug    = strings.clone(srv.slug, context.temp_allocator),
				name    = strings.clone(srv.name, context.temp_allocator),
				enabled = srv.enabled,
			})
		}
	}
	sync.mutex_unlock(&g_mcpx.mu)

	h := strings.trim_space(hint)
	if len(h) > 0 {
		for e in entries {
			if e.id == h || strings.equal_fold(e.slug, h) || strings.equal_fold(e.name, h) {
				if e.enabled {
					return strings.clone(e.id, allocator), true, ""
				}
				return "", false, strings.clone("That iMessage server is turned off in Settings > MCP servers.", allocator)
			}
		}
		return "", false, strings.clone("That iMessage server was removed or not found in Settings > MCP servers.", allocator)
	}

	enabled := make([dynamic]string, 0, len(entries), context.temp_allocator)
	for e in entries {
		if e.enabled do append(&enabled, e.id)
	}
	if len(enabled) == 0 {
		return "", false, strings.clone("Add iMessage in Settings > MCP servers first.", allocator)
	}
	if len(enabled) == 1 {
		return strings.clone(enabled[0], allocator), true, ""
	}
	return "", false, strings.clone("Multiple iMessage servers are configured. Specify the iMessage server ID or name as source_name.", allocator)
}

// Inspect a raw JSON-RPC response from `diri-imessage` tools/call and detect both
// JSON-RPC errors and MCP tool-level `isError: true` failures.
imessage_mcp_reply_ok :: proc(resp: string, allocator := context.temp_allocator) -> (ok: bool, msg: string) {
	v, perr := json.parse(transmute([]u8)resp, parse_integers = true, allocator = context.temp_allocator)
	ro, is_obj := v.(json.Object)
	if perr != .None || !is_obj {
		return false, strings.clone(len(resp) > 0 ? resp : "Invalid response from iMessage helper.", allocator)
	}
	if eo, has_err := ro["error"].(json.Object); has_err {
		return false, strings.clone(json_obj_str(eo, "message", "iMessage reply failed."), allocator)
	}
	res, has_res := ro["result"].(json.Object)
	if !has_res {
		return false, strings.clone("Invalid response from iMessage helper.", allocator)
	}
	txt := ""
	if arr, has_c := res["content"].(json.Array); has_c && len(arr) > 0 {
		if first, is_o := arr[0].(json.Object); is_o {
			txt = json_obj_str(first, "text")
		}
	}
	if json_obj_bool(res, "isError") {
		return false, strings.clone(len(txt) > 0 ? txt : "iMessage reply failed.", allocator)
	}
	return true, strings.clone(len(txt) > 0 ? txt : resp, allocator)
}
