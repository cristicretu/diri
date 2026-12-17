package diri

// MCP servers added, turned on or signed in to while an agent is already running.
//
// Agents read their server list once, when they start, and most never read it again. They all have
// Diri's own server from the start, so two of its tools reach the rest: diri_mcp_tools finds tools
// and diri_mcp_call runs one. They are the compact pair (mcpx_gateway.odin) under other names, and
// also serve an agent that dropped a server's connection.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"

// The answer to a tools/call `line` for one of the two, as the gateway gives it.
mcpx_late_rpc :: proc(srv: ^Mcp_Server, line: string, allocator := context.allocator, dir := "") -> string {
	v, err := json.parse(transmute([]u8)line, parse_integers = true, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	id := mcpx_raw(o, "id")
	if err != .None || len(id) == 0 do id = "null"
	p, _ := o["params"].(json.Object)
	args := mcpx_raw(p, "arguments")
	if len(args) == 0 || args[0] != '{' do args = "{}"
	body := fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":{{"name":"%s","arguments":%s}}}}`,
		id, json_obj_str(p, "name") == "diri_mcp_call" ? "call_tool" : "find_tools", args)
	session := len(srv.caller_session_id) > 0 ? srv.caller_session_id : "diri"

	// In the daemon that serves the gateway: no need to go over HTTP to ourselves.
	if g_mcpx.loaded && len(srv.sock_path) > 0 && g_mcpx.diri_sock == srv.sock_path && sync.atomic_load(&g_mcpx.gw.port) > 0 {
		_, reply := mcpx_rpc(session, "", body)
		return strings.clone(reply, allocator)
	}
	problem := "No MCP servers are on in Diri."
	if plan, ok := mcpx_inject_plan(session, dir); ok {
		auth := strings.concatenate({"Authorization: Bearer ", plan.token}, context.temp_allocator)
		r := mcpx_http("POST", fmt.tprintf("http://127.0.0.1:%d/mcp", plan.port), {"Content-Type: application/json", auth}, body, 3600)
		defer mcpx_http_resp_destroy(&r)
		if r.status == 200 do return strings.clone(strings.trim_space(r.body), allocator)
		problem = "Couldn't reach Diri's MCP servers."
	}
	return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{"content":[{{"type":"text","text":"%s"}}],"isError":true}}}}`, id, problem, allocator = allocator)
}
