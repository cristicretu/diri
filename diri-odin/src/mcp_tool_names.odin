package diri

// Names for MCP tool calls in the transcript and on approval cards.
//
// Every agent reports an MCP call differently: Claude as `mcp__<server>__<tool>`, agy (Gemini) as
// `call_mcp_tool` with ServerName / ToolName in its input, other ACP agents by title. All of them
// read the same here: "<Server> · <tool words>", with Diri's own two servers named the way the app
// names them ("Computer use · open app", "Diri · list sessions"). A step never reads just "tool".

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

// The part of a server's name a person knows it by: Claude Code calls a plugin's server
// "plugin_<plugin>_<server>" (usually the same word twice) and a claude.ai connector "claude_ai_<name>".
@(private = "file")
mcp_server_base :: proc(server: string) -> string {
	if s := strings.trim_prefix(server, "claude_ai_"); len(s) > 0 && len(s) < len(server) do return s
	s := strings.trim_prefix(server, "plugin_")
	if len(s) == 0 || len(s) == len(server) do return server
	if h := len(s) / 2; len(s) % 2 == 1 && s[h] == '_' && s[:h] == s[h + 1:] do return s[:h]
	return s
}

// "open_app" -> "open app"; "diri_list_sessions" on the diri server -> "list sessions";
// "slack_get_file_upload_url" on a Slack server -> "get file upload URL".
mcp_tool_words :: proc(server, tool: string, allocator := context.temp_allocator) -> string {
	t := tool
	base := server == CUA_MCP_SERVER_NAME ? "cua" : mcp_server_base(server)
	if n := len(base); n > 0 && len(t) > n + 1 && t[n] == '_' && strings.equal_fold(t[:n], base) do t = t[n + 1:]
	out, _ := strings.replace_all(t, "_", " ", context.temp_allocator)
	out, _ = strings.replace_all(out, "-", " ", context.temp_allocator)
	words := strings.fields(out, context.temp_allocator)
	for &w in words {
		switch w {
		case "url": w = "URL"
		case "id":  w = "ID"
		}
	}
	return strings.join(words, " ", allocator)
}

mcp_server_display :: proc(server: string, allocator := context.temp_allocator) -> string {
	switch server {
	case CUA_MCP_SERVER_NAME: return strings.clone("Computer use", allocator)
	case AGY_MCP_DIRI_NAME:   return strings.clone("Diri", allocator)
	}
	if len(server) == 0 do return strings.clone("Tool", allocator)
	name, _ := strings.replace_all(mcp_server_base(server), "_", " ", context.temp_allocator)
	if name[0] >= 'a' && name[0] <= 'z' {
		return fmt.aprintf("%c%s", rune(name[0] - 32), name[1:], allocator = allocator)
	}
	return strings.clone(name, allocator)
}

// "Computer use · open app".
mcp_tool_display :: proc(server, tool: string, allocator := context.temp_allocator) -> string {
	srv := mcp_server_display(server, context.temp_allocator)
	words := mcp_tool_words(server, tool, context.temp_allocator)
	if len(words) == 0 do return strings.clone(srv, allocator)
	return fmt.aprintf("%s · %s", srv, words, allocator = allocator)
}

// Splits Claude's `mcp__<server>__<tool>`. Server names may contain single underscores or dashes.
mcp_split_claude_name :: proc(name: string) -> (server, tool: string, ok: bool) {
	if !strings.has_prefix(name, "mcp__") do return
	rest := name[5:]
	sep := strings.index(rest, "__")
	if sep <= 0 || sep + 2 >= len(rest) do return
	return rest[:sep], rest[sep + 2:], true
}

// The rule/approval name Claude would use, so "Always" rules read the same for every agent.
mcp_claude_name :: proc(server, tool: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("mcp__%s__%s", server, tool, allocator = allocator)
}

// A short "key: value" line for an MCP call's arguments, for the approval card. "" = none.
mcp_args_line :: proc(args: json.Value, max_len := 200, allocator := context.temp_allocator) -> string {
	obj, ok := args.(json.Object)
	if !ok || len(obj) == 0 do return ""
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	n := 0
	for k, v in obj {
		if k == "toolSummary" do continue
		low := strings.to_lower(k, context.temp_allocator)
		val := ""
		if strings.contains(low, "token") || strings.contains(low, "secret") || strings.contains(low, "password") || low == "api_key" {
			val = "••••••••"
		} else {
			#partial switch x in v {
			case json.String:  val = x
			case json.Integer: val = fmt.tprintf("%d", x)
			case json.Float:   val = fmt.tprintf("%v", x)
			case json.Boolean: val = x ? "true" : "false"
			case:
				b, err := json.marshal(v, allocator = context.temp_allocator)
				if err == nil do val = string(b)
			}
		}
		if n > 0 do strings.write_string(&sb, ", ")
		fmt.sbprintf(&sb, "%s: %s", k, val)
		n += 1
	}
	s := strings.to_string(sb)
	if len(s) > max_len {
		k := max_len
		for k > 0 && (s[k] & 0xC0) == 0x80 do k -= 1
		s = fmt.tprintf("%s…", s[:k])
	}
	return strings.clone(s, allocator)
}

// agy's `call_mcp_tool` input ({ServerName, ToolName, Arguments}). ok=false for other tools.
agy_mcp_call_of :: proc(input: json.Object) -> (server, tool: string, ok: bool) {
	server = json_obj_str(input, "ServerName", "")
	tool = json_obj_str(input, "ToolName", "")
	return server, tool, len(server) > 0 && len(tool) > 0
}

// Did agy report this tool error as a permission denial?
agy_error_is_denial :: proc(msg: string) -> bool {
	low := strings.to_lower(msg, context.temp_allocator)
	return strings.contains(low, "permission check failed") || strings.contains(low, "denied permission") || strings.contains(low, "permission denied")
}

// A step label for one of agy's own tools (`agy -p` stream-json tool steps).
agy_tool_label :: proc(tool_name: string, params: json.Object, allocator := context.temp_allocator) -> string {
	if server, tool, ok := agy_mcp_call_of(params); ok do return mcp_tool_display(server, tool, allocator)
	path_of :: proc(p: json.Object) -> string {
		for key in ([?]string{"AbsolutePath", "TargetFile", "File", "Path", "DirectoryPath", "SearchPath"}) {
			if s := json_obj_str(p, key, ""); len(s) > 0 do return mtn_short_path(s)
		}
		return ""
	}
	switch tool_name {
	case "run_command":
		if cmd := mtn_clip(json_obj_str(params, "CommandLine", ""), 66); len(cmd) > 0 do return fmt.aprintf("Run %s", cmd, allocator = allocator)
		return strings.clone("Run command", allocator)
	case "view_file":
		if p := path_of(params); len(p) > 0 do return fmt.aprintf("Read %s", p, allocator = allocator)
		return strings.clone("Read file", allocator)
	case "write_to_file":
		if p := path_of(params); len(p) > 0 do return fmt.aprintf("Wrote %s", p, allocator = allocator)
		return strings.clone("Wrote file", allocator)
	case "replace_file_content", "multi_replace_file_content", "sed_file":
		if p := path_of(params); len(p) > 0 do return fmt.aprintf("Edited %s", p, allocator = allocator)
		return strings.clone("Edited file", allocator)
	case "grep_search", "find_by_name":
		if q := mtn_clip(json_obj_str(params, "Query", json_obj_str(params, "Pattern", "")), 56); len(q) > 0 do return fmt.aprintf("Search %s", q, allocator = allocator)
		return strings.clone("Search codebase", allocator)
	case "list_dir":
		if p := path_of(params); len(p) > 0 do return fmt.aprintf("List %s", p, allocator = allocator)
		return strings.clone("List folder", allocator)
	case "read_url_content":
		if u := json_obj_str(params, "Url", ""); len(u) > 0 do return fmt.aprintf("Fetch %s", acp_host_of(u), allocator = allocator)
		return strings.clone("Fetch web page", allocator)
	case "search_web":
		if q := mtn_clip(json_obj_str(params, "query", json_obj_str(params, "Query", "")), 58); len(q) > 0 do return fmt.aprintf("Web search: %s", q, allocator = allocator)
		return strings.clone("Web search", allocator)
	case "", "tool":
		return strings.clone("Used a tool", allocator)
	}
	words, _ := strings.replace_all(tool_name, "_", " ", context.temp_allocator)
	if len(words) > 0 && words[0] >= 'a' && words[0] <= 'z' {
		return fmt.aprintf("%c%s", rune(words[0] - 32), words[1:], allocator = allocator)
	}
	return strings.clone(words, allocator)
}

@(private = "file")
acp_host_of :: proc(u: string) -> string {
	h := strings.trim_prefix(strings.trim_prefix(u, "https://"), "http://")
	if sl := strings.index_byte(h, '/'); sl > 0 do h = h[:sl]
	return h
}

// The plain line under a turn that ended on a denied tool with nothing else to say.
tool_denied_line :: proc(agent: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s wasn't allowed to use this tool.", len(agent) > 0 ? agent : "The agent", allocator = allocator)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_mcp_tool_display_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, mcp_tool_display(CUA_MCP_SERVER_NAME, "open_app"), "Computer use · open app")
	testing.expect_value(t, mcp_tool_display("diri", "diri_list_sessions"), "Diri · list sessions")
	testing.expect_value(t, mcp_tool_display("paper", "get-page"), "Paper · get page")
	testing.expect_value(t, mcp_tool_display("plugin_slack_slack", "slack_get_file_upload_url"), "Slack · get file upload URL")
	testing.expect_value(t, mcp_tool_display(CUA_MCP_SERVER_NAME, "cua_list_surfaces"), "Computer use · list surfaces")
	testing.expect_value(t, mcp_tool_display("plugin_tools_search", "find"), "Tools search · find")
	testing.expect_value(t, mcp_tool_display("claude_ai_Gmail", "list_labels"), "Gmail · list labels")
	testing.expect_value(t, mcp_tool_display("slack", "slack_"), "Slack · slack")
	s, tool, ok := mcp_split_claude_name("mcp__diri-computer-use__click")
	testing.expect(t, ok)
	testing.expect_value(t, s, "diri-computer-use")
	testing.expect_value(t, tool, "click")
	_, _, ok = mcp_split_claude_name("Bash")
	testing.expect(t, !ok)
	// Claude's step label uses the same names.
	testing.expect_value(t, format_claude_tool_step("mcp__diri-computer-use__open_app", nil, false), "Computer use · open app")
}

@(test)
test_agy_tool_labels_never_say_tool :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	v, _ := json.parse(transmute([]u8)string(`{"ServerName":"diri-computer-use","ToolName":"open_app","Arguments":{"app":"Safari"}}`), allocator = context.temp_allocator)
	testing.expect_value(t, agy_tool_label("call_mcp_tool", v.(json.Object)), "Computer use · open app")
	v2, _ := json.parse(transmute([]u8)string(`{"CommandLine":"ls -la"}`), allocator = context.temp_allocator)
	testing.expect_value(t, agy_tool_label("run_command", v2.(json.Object)), "Run ls -la")
	testing.expect_value(t, agy_tool_label("tool", nil), "Used a tool")
	testing.expect_value(t, agy_tool_label("generate_image", nil), "Generate image")
	testing.expect(t, agy_error_is_denial("permission check failed for mcp \"fake/ping\": user denied permission for mcp(fake/ping)"))
	testing.expect_value(t, mcp_args_line(v.(json.Object)["Arguments"]), "app: Safari")
	v3, _ := json.parse(transmute([]u8)string(`{"kind":"slack","app_token":"xapp-secret-1","bot_token":"xoxb-secret-2","secret":"shh"}`), allocator = context.temp_allocator)
	redacted := mcp_args_line(v3)
	testing.expect(t, !strings.contains(redacted, "xapp-secret-1") && !strings.contains(redacted, "xoxb-secret-2") && !strings.contains(redacted, "shh"), "mcp_args_line redacts secrets")
	testing.expect(t, strings.contains(redacted, "kind: slack") && strings.contains(redacted, "••••••••"), "mcp_args_line keeps non-secret fields")
}

@(private = "file")
mtn_short_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	last := strings.last_index_byte(p, '/')
	if last < 0 do return p
	if prev := strings.last_index_byte(p[:last], '/'); prev >= 0 && prev + 1 < len(p) do return p[prev + 1:]
	return p[last + 1:]
}

@(private = "file")
mtn_clip :: proc(s: string, max_len: int) -> string {
	tr := strings.trim_space(s)
	if nl := strings.index_byte(tr, '\n'); nl >= 0 do tr = strings.trim_space(tr[:nl])
	if len(tr) <= max_len do return tr
	k := max_len
	for k > 0 && (tr[k] & 0xC0) == 0x80 do k -= 1
	return tr[:k]
}
