package diri

// What a session sends that nobody asked for (docs/bench.md, Tokens). The request sizes themselves
// are measured with the real CLI by scripts/bench/tokens.py.

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private = "file")
title_thread :: proc(title: string, said: []string, parent := "") -> Store_Thread {
	th := Store_Thread{title = title, parent_id = parent}
	th.messages = make([dynamic]Store_Message, context.temp_allocator)
	for s in said do append(&th.messages, Store_Message{from_user = true, text = s}, Store_Message{text = "ok"})
	return th
}

@(test)
test_title_call_only_when_there_is_something_to_name :: proc(t: ^testing.T) {
	long :: "The login form loses the email when the password is wrong"
	hi := title_thread("hi", {"hi"})
	testing.expect(t, !title_due(&hi, true), "hi is its own title")
	first := title_thread(long, {long})
	testing.expect(t, title_due(&first, true), "a real first message is named")
	second := title_thread("hi", {"hi", long})
	testing.expect(t, title_due(&second, false), "named after the first message that says something")
	later := title_thread(long, {long, "Now do the same for the sign-up form please"})
	testing.expect(t, !title_due(&later, false), "named once")
	renamed := title_thread("Login work", {"hi", long})
	testing.expect(t, !title_due(&renamed, false), "a typed title stays")
	child := title_thread(long, {long}, "t-parent")
	testing.expect(t, !title_due(&child, true), "child sessions are not named")
	routed := title_thread(long, {long})
	routed.event_route_id = "route-1"
	testing.expect(t, !title_due(&routed, true), "event-routed sessions are not auto-titled")
	relayed := title_thread(long, {long})
	relayed.turn_by = "peer-1"
	testing.expect(t, !title_due(&relayed, true), "group-relayed turns are not auto-titled")
	cjk := title_thread("修复", {"修复登录表单在密码错误时丢失电子邮件地址的问题并添加测试用例"})
	testing.expect(t, title_due(&cjk, true), "no spaces does not mean short")
}

@(test)
test_prompt_suggestion_skips_trivial_greetings :: proc(t: ^testing.T) {
	d: Daemon
	append(&d.clients, Daemon_Client_Conn{fd = 1})
	defer delete(d.clients)

	for msg in ([?]string{"hi", "Hello!", "hey?", "thanks.", "ok"}) {
		th := title_thread(msg, {msg})
		testing.expectf(t, !prompt_suggestion_enabled(&d, &th), "no extra suggestion call for %q", msg)
	}
	for msg in ([?]string{"one", "check the build", "suggest", "Fix the retry backoff in auto_resume.odin"}) {
		th := title_thread(msg, {msg})
		testing.expectf(t, prompt_suggestion_enabled(&d, &th), "suggestions stay enabled for %q", msg)
	}
}

@(test)
test_claude_chat_leaves_out_tools_that_cannot_work :: proc(t: ^testing.T) {
	spec := model_spec_by_id("claude-opus-5-5")
	argv := build_provider_argv(spec, "", "hi", context.temp_allocator, nil, {"--mcp-config", "x.json"}, true)
	at := -1
	for a, i in argv do if a != nil && string(a) == "--disallowedTools" do at = i
	testing.expect(t, at > 0, "flag present")
	testing.expect_value(t, string(argv[at + 1]), CLAUDE_CHAT_NO_TOOLS)
	testing.expect(t, strings.has_prefix(string(argv[at + 2]), "--"), "the list takes any number of names, so a flag must follow it")
}

// The tools and instructions are in front of every request: the same bytes each time, or no turn
// after the first is read from the cache. Their size is what agents without tool search pay.
@(test)
test_mcp_prefix_is_stable_and_small :: proc(t: ^testing.T) {
	a := mcp_build_tools_list_json(context.temp_allocator)
	testing.expect_value(t, mcp_build_tools_list_json(context.temp_allocator), a)
	testing.expectf(t, len(a) / 4 < 4000, "full tool list is %d tokens (budget < 4000)", len(a) / 4)

	lazy := mcp_build_tools_list_json_lazy(context.temp_allocator)
	testing.expect_value(t, mcp_build_tools_list_json_lazy(context.temp_allocator), lazy)
	testing.expectf(t, len(lazy) / 4 < 1600, "lazy tool list is %d tokens (budget < 1600)", len(lazy) / 4)
	testing.expect(t, len(lazy) * 2 < len(a), "lazy catalog cuts schema prefix by >50%")
	i := mcp_build_initialize_result_json("2025-06-18", context.temp_allocator)
	testing.expect_value(t, mcp_build_initialize_result_json("2025-06-18", context.temp_allocator), i)
	v, _ := json.parse(transmute([]u8)i, allocator = context.temp_allocator)
	text := json_obj_str(v.(json.Object), "instructions", "")
	testing.expectf(t, len(text) < 380, "instructions are %d characters (budget < 380)", len(text))
	testing.expect(t, strings.contains(text[:250], "diri_schedule_agent"), "Codex shows the first 250 characters")
}

@(test)
test_mcp_lazy_schemas_preserve_full_tool_parity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	srv := Mcp_Server{lazy_schemas = true}

	// Lazy tools/list exposes core orchestration + diri_describe_tool.
	list_reply, has := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has, "lazy tools/list replied")
	testing.expect(t, strings.contains(list_reply, `"name":"diri_open_session"`), "core tool present")
	testing.expect(t, strings.contains(list_reply, `"name":"diri_describe_tool"`), "describe helper present")
	testing.expect(t, !strings.contains(list_reply, `"name":"diri_notes_update_block"`), "secondary schema omitted from prefix")

	// diri_describe_tool fetches exact full schema for any secondary tool on demand.
	desc_reply, has_d := mcp_handle_jsonrpc_line(
		&srv,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"diri_describe_tool","arguments":{"name":"diri_schedule_agent"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, has_d && strings.contains(desc_reply, `"isError":false`), "describe_tool succeeded")
	testing.expect(t, strings.contains(desc_reply, "diri_schedule_agent") && strings.contains(desc_reply, "in_minutes"), "full schedule schema returned")

	// Empty name lists all tools cleanly.
	idx_reply, has_idx := mcp_handle_jsonrpc_line(
		&srv,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"diri_describe_tool","arguments":{}}}`,
		context.temp_allocator,
	)
	testing.expect(t, has_idx && strings.contains(idx_reply, "diri_create_route") && strings.contains(idx_reply, "diri_notes_create"), "index includes all secondary tools")

	// diri://tool-schemas resource serves the complete JSON catalog.
	res_reply, has_r := mcp_handle_jsonrpc_line(
		&srv,
		`{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"diri://tool-schemas"}}`,
		context.temp_allocator,
	)
	testing.expect(t, has_r && strings.contains(res_reply, "diri_notes_update_block"), "resource exposes full schemas")
}
