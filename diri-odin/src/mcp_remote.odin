package diri

// MCP tools for hosts: diri_list_hosts, the `host` argument of diri_open_session, and
// diri_open_sessions (several chats at once, e.g. ten on one host under the calling session).
// A chat with a host runs its agent CLI there (remote_chat.odin) and nests under its parent like
// any child session.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

MCP_OPEN_SESSIONS_MAX :: 20

// Tests point this at a fixture file; "" = ~/.diri-odin/hosts.json (written by the app).
g_mcp_hosts_path: string

mcp_remote_hosts :: proc(allocator := context.temp_allocator) -> []string {
	path := len(g_mcp_hosts_path) > 0 ? g_mcp_hosts_path : fmt.tprintf("%s/hosts.json", diri_data_dir(context.temp_allocator))
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return nil
	hosts := remote_parse_hosts(data, context.temp_allocator)
	out := make([]string, len(hosts), allocator)
	for h, i in hosts do out[i] = strings.clone(h.name, allocator)
	return out
}

// "" when `host` is usable (empty = this Mac), else what to tell the caller.
mcp_remote_check_host :: proc(host, kind: string) -> string {
	if len(host) == 0 || host == "local" do return ""
	hosts := mcp_remote_hosts()
	found := false
	for h in hosts do if h == host {found = true; break}
	if !found {
		if len(hosts) == 0 do return fmt.tprintf("No host named %s. No hosts are connected yet; add one in Diri with Connect a host.", host)
		return fmt.tprintf("No host named %s. Hosts: %s.", host, strings.join(hosts, ", ", context.temp_allocator))
	}
	if kind != "chat" do return fmt.tprintf("On a host, kind must be chat (got %s).", kind)
	return ""
}

mcp_tool_list_hosts :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	hosts := mcp_remote_hosts()
	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	has_snap, _ := mcp_daemon_fetch_state(srv.sock_path, &snap)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"hosts":[`)
	for h, i in hosts {
		if i > 0 do strings.write_byte(&sb, ',')
		sessions, running := 0, 0
		if has_snap {
			for &t in snap.state.threads do if t.host == h && !t.archived {
				sessions += 1
				if thread_working(&t) do running += 1
			}
		}
		strings.write_string(&sb, `{"name":`)
		json_write_str(&sb, h)
		fmt.sbprintf(&sb, `,"chat_sessions":%d,"running":%d}`, sessions, running)
	}
	strings.write_string(&sb, `],"note":"Pass a host name as host to diri_open_session or diri_open_sessions. Sessions there use that host's own agent login."}`)
	return strings.to_string(sb), false
}

// Several chats at once. Either `sessions` (an array of diri_open_session arguments) or
// `count` copies of the shared arguments; shared arguments (host, model_id, cwd,
// parent_session_id, ...) fill whatever an item leaves out. The prompt is the exception: an
// item's own prompt and the shared one are both sent, the item's first, or the shared one where
// the item writes `{shared}` (a shared brief plus one task each). `{n}` in a prompt or title is
// the 1-based index.
mcp_tool_open_sessions :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	items: [dynamic]json.Object
	items.allocator = context.temp_allocator
	if sv, ok := args["sessions"]; ok {
		if arr, is_arr := sv.(json.Array); is_arr {
			for it in arr do if o, is_o := it.(json.Object); is_o do append(&items, o)
		}
	}
	if len(items) == 0 {
		n := json_obj_int(args, "count", 0)
		if n <= 0 do return strings.clone("Give sessions (an array) or count.", allocator), true
		for _ in 0 ..< min(n, MCP_OPEN_SESSIONS_MAX + 1) do append(&items, json.Object{})
	}
	if len(items) > MCP_OPEN_SESSIONS_MAX {
		return fmt.aprintf("At most %d sessions per call.", MCP_OPEN_SESSIONS_MAX, allocator = allocator), true
	}
	// Check the host once, before anything starts.
	for it, i in items {
		host := json_obj_str(it, "host", json_obj_str(args, "host", ""))
		kind := json_obj_str(it, "kind", json_obj_str(args, "kind", "chat"))
		if msg := mcp_remote_check_host(host, kind); len(msg) > 0 {
			return fmt.aprintf("Session %d: %s", i + 1, msg, allocator = allocator), true
		}
	}

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"sessions":[`)
	failed := 0
	for it, i in items {
		merged := make(json.Object, context.temp_allocator)
		for k, v in args do if k != "sessions" && k != "count" do merged[k] = v
		for k, v in it do merged[k] = v
		if p := mcp_open_sessions_prompt(json_obj_str(it, "prompt", ""), json_obj_str(args, "prompt", "")); len(p) > 0 do merged["prompt"] = json.String(p)
		for key in ([]string{"prompt", "title"}) {
			if s, ok := merged[key].(json.String); ok && strings.contains(s, "{n}") {
				r, _ := strings.replace_all(s, "{n}", fmt.tprint(i + 1), context.temp_allocator)
				merged[key] = json.String(r)
			}
		}
		res, is_err := mcp_tool_open_session(srv, merged, context.temp_allocator)
		if i > 0 do strings.write_byte(&sb, ',')
		if is_err {
			failed += 1
			strings.write_string(&sb, `{"ok":false,"error":`)
			json_write_str(&sb, res)
			strings.write_byte(&sb, '}')
		} else {
			strings.write_string(&sb, len(res) > 0 ? res : `{"ok":true}`)
		}
	}
	fmt.sbprintf(&sb, `],"opened":%d,"failed":%d}`, len(items) - failed, failed)
	return strings.to_string(sb), failed == len(items)
}

// One session's prompt: its own and the shared one (see mcp_tool_open_sessions).
mcp_open_sessions_prompt :: proc(own, shared: string) -> string {
	own_t, shared_t := strings.trim_space(own), strings.trim_space(shared)
	if strings.contains(own_t, "{shared}") {
		r, _ := strings.replace_all(own_t, "{shared}", shared_t, context.temp_allocator)
		return strings.trim_space(r)
	}
	if len(own_t) == 0 do return shared_t
	if len(shared_t) == 0 do return own_t
	return strings.concatenate({own_t, "\n\n", shared_t}, context.temp_allocator)
}
