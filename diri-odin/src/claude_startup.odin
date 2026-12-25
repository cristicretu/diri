package diri

// How long a Claude turn waits for slow MCP servers before it asks the model.
//
// Every turn is a new `claude -p`. Given --mcp-config (Diri's own tools), it holds the first request
// until each of the person's servers has connected or failed: one that is slow or broken delays every
// message by seconds. Diri's servers are on this machine and connect in well under the wait below;
// the others go on connecting, and Claude finds their tools with tool search once they are there.
//
// Without tool search a late server's tools are missing from the turn, so there the wait stays.

import "core:fmt"
import "core:os"
import "core:strings"

CLAUDE_MCP_WAIT :: "CLAUDE_CODE_MCP_STARTUP_WAIT_MS=250" // Claude Code before 2.1.274 ignores it

// Named in the environment, the arguments or a settings file, any of these leaves the wait alone:
// tool search may be off, or the person has chosen how long to wait.
CLAUDE_MCP_WAIT_KEEP := [?]string{
	"CLAUDE_CODE_MCP_STARTUP_WAIT_MS",
	"MCP_CONNECTION_NONBLOCKING",
	"ENABLE_TOOL_SEARCH",
	"ToolSearch",
	"ANTHROPIC_BASE_URL",
	"CLAUDE_CODE_USE_BEDROCK",
	"CLAUDE_CODE_USE_VERTEX",
	"CLAUDE_CODE_USE_FOUNDRY",
	"CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS",
}

@(private = "file")
claude_mcp_wait_named :: proc(text: string) -> bool {
	for k in CLAUDE_MCP_WAIT_KEEP do if strings.contains(text, k) do return true
	return false
}

// Models known to use tool search well. Haiku and names Diri can't place keep the wait.
claude_mcp_wait_model :: proc(model_id: string) -> bool {
	for m in ([?]string{"opus", "sonnet", "fable"}) do if strings.contains(model_id, m) do return true
	return false
}

// The settings file Claude Code reads from the machine's administrator.
@(private = "file")
claude_managed_settings :: proc() -> string {
	when ODIN_OS == .Darwin do return "/Library/Application Support/ClaudeCode/managed-settings.json"
	else when ODIN_OS == .Windows do return `C:\Program Files\ClaudeCode\managed-settings.json`
	else do return "/etc/claude-code/managed-settings.json"
}

@(private = "file")
claude_mcp_wait_file :: proc(path: string) -> (named, read: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return false, false
	return claude_mcp_wait_named(string(data)), true
}

// A person's --settings: JSON was looked at with the arguments, a file has to be opened. One that
// can't be read here may say anything.
@(private = "file")
claude_mcp_wait_settings_arg :: proc(value, cwd: string) -> bool {
	v := strings.trim_space(value)
	if len(v) == 0 || v[0] == '{' do return false
	if !path_abs(v) {
		if len(cwd) == 0 do return true
		v = fmt.tprintf("%s/%s", cwd, v)
	}
	named, read := claude_mcp_wait_file(v)
	return named || !read
}

// Last, once argv has the agent's own environment and arguments.
claude_mcp_wait_argv :: proc(argv: ^[dynamic]cstring, model_id, config_dir, cwd: string) {
	if !claude_mcp_wait_model(model_id) do return
	has_servers := false
	for a, i in argv do if a != nil {
		s := string(a)
		if s == "--mcp-config" do has_servers = true
		if claude_mcp_wait_named(s) do return
		if s == "--settings" && i + 1 < len(argv) && argv[i + 1] != nil && claude_mcp_wait_settings_arg(string(argv[i + 1]), cwd) do return
		if strings.has_prefix(s, "--settings=") && claude_mcp_wait_settings_arg(s[len("--settings="):], cwd) do return
	}
	if !has_servers do return
	for k in CLAUDE_MCP_WAIT_KEEP do if _, set := os.lookup_env(k, context.temp_allocator); set do return
	if named, _ := claude_mcp_wait_file(claude_managed_settings()); named do return
	if named, _ := claude_mcp_wait_file(fmt.tprintf("%s/settings.json", config_dir)); named do return
	// The project's settings may be in a folder above the one the chat is in.
	for dir := cwd; len(dir) > 0; {
		for f in ([?]string{"settings.json", "settings.local.json"}) {
			if named, _ := claude_mcp_wait_file(fmt.tprintf("%s/.claude/%s", dir, f)); named do return
		}
		up := strings.last_index_any(dir, "/\\")
		if up <= 0 do break
		dir = dir[:up]
	}
	if string(argv[0]) == "/usr/bin/env" do inject_at(argv, 1, cstring(CLAUDE_MCP_WAIT))
	else do inject_at(argv, 0, cstring("/usr/bin/env"), cstring(CLAUDE_MCP_WAIT))
}
