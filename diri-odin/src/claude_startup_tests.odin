package diri

import "core:fmt"
import "core:os"
import "core:testing"

@(private = "file")
cs_waits_less :: proc(model, dir, cwd: string, args: ..cstring) -> bool {
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, ..args)
	claude_mcp_wait_argv(&argv, model, dir, cwd)
	n := 0
	for a in argv do if string(a) == CLAUDE_MCP_WAIT do n += 1
	return n == 1 && string(argv[0]) == "/usr/bin/env" && string(argv[1]) == CLAUDE_MCP_WAIT && string(argv[len(argv) - 1]) == string(args[len(args) - 1])
}

@(test)
test_claude_turn_does_not_wait_for_slow_servers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for k in CLAUDE_MCP_WAIT_KEEP do if _, set := os.lookup_env(k, context.temp_allocator); set do return // this shell has chosen
	dir := fmt.tprintf("/tmp/diri_claude_wait_%d", os.get_pid())
	_ = os.make_directory_all(fmt.tprintf("%s/repo/.claude", dir))
	defer os.remove_all(dir)
	repo := fmt.tprintf("%s/repo", dir)
	M :: cstring("--mcp-config")

	testing.expect(t, cs_waits_less("claude-opus-5-6", dir, repo, "claude", "-p", M, "/x.json"))
	testing.expect(t, cs_waits_less("claude-sonnet-5-6", dir, "", "/usr/bin/env", "PATH=/bin", "claude", "-p", M, "/x.json"), "after an environment that is there")

	testing.expect(t, !cs_waits_less("claude-opus-5-6", dir, repo, "claude", "-p"), "no servers from Diri: Claude Code doesn't wait")
	testing.expect(t, !cs_waits_less("claude-haiku-4-5", dir, repo, "claude", M, "/x.json"))
	testing.expect(t, !cs_waits_less("default", dir, repo, "claude", M, "/x.json"), "may be any model")
	testing.expect(t, !cs_waits_less("claude-opus-5-6", dir, repo, "/usr/bin/env", "CLAUDE_CODE_MCP_STARTUP_WAIT_MS=9000", "claude", M, "/x.json"), "the person's own wait")
	testing.expect(t, !cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json", "--disallowedTools", "ToolSearch"))

	own := fmt.tprintf("%s/repo/own.json", dir)
	own_c := fmt.ctprintf("%s", own)
	OFF :: `{"env":{"ENABLE_TOOL_SEARCH":"false"}}`
	_ = os.write_entire_file(own, transmute([]u8)string(OFF))
	testing.expect(t, !cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json", "--settings", own_c), "a settings file in the arguments")
	testing.expect(t, !cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json", "--settings=own.json"), "relative to the chat's folder")
	_ = os.write_entire_file(own, transmute([]u8)string(`{"model":"opus"}`))
	testing.expect(t, cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json", "--settings", own_c), "one that says nothing of it")
	testing.expect(t, !cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json", "--settings", "gone.json"), "one that can't be read")
	testing.expect(t, cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json", "--settings", `{"fastMode":true}`), "Diri's own")

	for f in ([?]string{"settings.json", "repo/.claude/settings.json", "repo/.claude/settings.local.json"}) {
		path := fmt.tprintf("%s/%s", dir, f)
		_ = os.write_entire_file(path, transmute([]u8)string(OFF))
		testing.expectf(t, !cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json"), "%s turns tool search off", f)
		if f != "settings.json" do testing.expectf(t, !cs_waits_less("claude-opus-5-6", dir, fmt.tprintf("%s/a/b", repo), "claude", M, "/x.json"), "%s, from a folder below", f)
		_ = os.remove(path)
	}
	testing.expect(t, cs_waits_less("claude-opus-5-6", dir, repo, "claude", M, "/x.json"))
}
