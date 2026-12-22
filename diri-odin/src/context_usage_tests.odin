package diri

import "core:encoding/json"
import "core:strings"
import "core:testing"

// Claude Code 2.1.353's answer in a chat with MCP servers, started with --autocompact 200000. Trimmed:
// the grid, skills and memory files are left out, and two of the 59 MCP tools stand for the rest.
CTX_TEST_ANSWER :: `{"categories":[{"id":"system_prompt","name":"System prompt","tokens":3108,"color":"promptBorder","kind":"used"},{"id":"system_tools","name":"System tools","tokens":11424,"kind":"used"},{"id":"mcp_instructions","name":"MCP server instructions","tokens":1116,"kind":"used"},{"id":"mcp_tools_deferred","name":"MCP tools (deferred)","tokens":23782,"isDeferred":true,"kind":"deferred"},{"id":"system_tools_deferred","name":"System tools (deferred)","tokens":15219,"isDeferred":true,"kind":"deferred"},{"id":"memory_files","name":"Memory files","tokens":361,"kind":"used"},{"id":"skills","name":"Skills","tokens":9952,"kind":"used"},{"id":"messages","name":"Messages","tokens":5995,"kind":"used"},{"id":"autocompact_buffer","name":"Autocompact buffer","tokens":33000,"kind":"buffer"},{"id":"free_space","name":"Free space","tokens":135044,"kind":"free"}],"totalTokens":31956,"maxTokens":200000,"rawMaxTokens":200000,"autocompactSource":"settings","percentage":16,"model":"claude-haiku-5-5","mcpTools":[{"name":"mcp__a__click","serverName":"a","tokens":246,"isLoaded":false},{"name":"mcp__a__close","serverName":"a","tokens":147,"isLoaded":false}],"autoCompactThreshold":167000,"isAutoCompactEnabled":true}`

@(private = "file")
ct_obj :: proc(s: string) -> json.Object {
	v, _ := json.parse_string(s, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
ct_part :: proc(b: ^Ctx_Breakdown, id: string) -> Ctx_Part {
	for p in b.parts[:b.n] do if p.id == id do return p
	return {}
}

@(test)
test_context_breakdown_reads_claudes_answer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b, ok := ctx_breakdown_from_response(ct_obj(CTX_TEST_ANSWER), 200_000)
	testing.expect(t, ok)
	testing.expect_value(t, b.n, 10)
	testing.expect_value(t, b.used, i64(31956))
	testing.expect_value(t, b.window, i64(200000))

	// The parts are the total, and with what is left they are the window.
	used, all: i64
	for p in b.parts[:b.n] {
		if p.kind == .Used do used += p.tokens
		if p.kind != .Deferred do all += p.tokens
	}
	testing.expect_value(t, used, b.used)
	testing.expect_value(t, all, b.window)
	testing.expect_value(t, ct_part(&b, "mcp_tools_deferred"), Ctx_Part{.Deferred, "mcp_tools_deferred", "MCP tools (deferred)", 23782, 2})

	// As it is kept.
	text := ctx_breakdown_write(&b)
	back, bok := ctx_breakdown_read(text)
	testing.expect(t, bok)
	testing.expect_value(t, back, b)

	// A later build's extra fields and lines are passed over.
	more, mok := ctx_breakdown_read("total\t100\t200\t0\t9\t9\nused\tmessages\t100\t0\tMessages\tnew\nfuture\tx\t5\t0\tX")
	testing.expect(t, mok)
	testing.expect_value(t, more.n, 1)
	testing.expect_value(t, more.parts[0].name, "Messages")

	// Nothing is made up from an answer without the numbers.
	for bad in ([?]string{`{}`, `{"categories":[]}`, `{"categories":[],"totalTokens":5,"maxTokens":10}`, `{"categories":[{"id":"messages","tokens":5,"kind":"used"}],"maxTokens":10}`, `{"categories":[{"id":"messages","tokens":5,"kind":"used"}],"totalTokens":5}`}) {
		_, bad_ok := ctx_breakdown_from_response(ct_obj(bad), 0)
		testing.expect(t, !bad_ok, bad)
	}
	for bad in ([?]string{"", "total", "total\t5\t10\t0", "used\tmessages\t5\t0\tMessages"}) {
		_, bad_ok := ctx_breakdown_read(bad)
		testing.expect(t, !bad_ok, bad)
	}
}

@(test)
test_context_parts_order_and_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b, _ := ctx_breakdown_from_response(ct_obj(CTX_TEST_ANSWER), 0)
	b.parts[b.n] = Ctx_Part{.Used, "custom_agents", "Custom agents", 40, 0} // not one this build names
	b.n += 1
	ctx_parts_sort(&b)
	want := [?]string{"Messages", "System tools", "System prompt", "Skills", "MCP server instructions", "Memory files", "Custom agents", "Auto-compact buffer", "Free space", "2 MCP tools not loaded", "System tools not loaded"}
	if testing.expect_value(t, b.n, len(want)) do for w, i in want do testing.expect_value(t, ctx_part_label(&b.parts[i], .EN), w)

	buf: [24]u8
	for c in ([?]struct {n: i64, s: string}{{0, "0"}, {361, "361"}, {999, "999"}, {1000, "1K"}, {93_500, "93.5K"}, {31_956, "32K"}, {400_000, "400K"}, {999_949, "999.9K"}, {999_950, "1M"}, {1_000_000, "1M"}, {1_250_000, "1.3M"}}) {
		testing.expect_value(t, ctx_tokens_text(buf[:], c.n), c.s)
	}

	// The note tells when a threshold just picked starts.
	th := Store_Thread{}
	b.asked = 200_000
	testing.expect_value(t, ctx_compact_note(&th, &b, true, 200_000, .EN), tr(.EN, .Ctx_Compact_Note))
	testing.expect_value(t, ctx_compact_note(&th, &b, true, 0, .EN), tr(.EN, .Ctx_Next_Message))
	th.background = true
	testing.expect_value(t, ctx_compact_note(&th, &b, true, 0, .EN), tr(.EN, .Ctx_After_Background))
	th.running = true
	testing.expect_value(t, ctx_compact_note(&th, &b, true, 0, .EN), tr(.EN, .Ctx_After_Reply))
	testing.expect_value(t, ctx_compact_note(&th, &b, false, 0, .EN), tr(.EN, .Ctx_Compact_Note))
}

@(test)
test_auto_compact_launch_flag :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	flag :: proc(model: string, tokens: i64, extra: []string = nil) -> (val: string, n: int) {
		argv := build_provider_argv(model_spec_by_id(model), "sid-1", "hi", context.temp_allocator, nil, extra, true, .Unset, false, Claude_Launch{auto_compact = tokens})
		for a, i in argv do if a == "--autocompact" {
			n += 1
			val = string(argv[i + 1])
		}
		return
	}
	for c in ([?]struct {tokens: i64, val: string}{{0, ""}, {100_000, "100000"}, {200_000, "200000"}, {99_999, ""}, {-5, ""}, {9_000_000, "1000000"}}) {
		val, n := flag("claude-opus-5-5", c.tokens)
		testing.expect_value(t, val, c.val)
		testing.expect_value(t, n, len(c.val) > 0 ? 1 : 0)
	}
	// The person's own launch arguments win.
	val, n := flag("claude-opus-5-5", 200_000, {"--autocompact", "500000"})
	testing.expect_value(t, val, "500000")
	testing.expect_value(t, n, 1)
	_, n = flag("claude-opus-5-5", 200_000, {"--autocompact=500000"})
	testing.expect_value(t, n, 0)
	_, n = flag("gpt-6.2-sol", 200_000)
	testing.expect_value(t, n, 0)
}

@(test)
test_auto_compact_is_kept_with_claudes_defaults :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(0))
	testing.expect(t, !strings.contains(agent_defaults_snapshot_json(), "auto_compact"), "Auto isn't written")

	// From the app, and nothing else about Claude changes with it.
	agent_defaults_set_extra_args(.Claude, "--max-turns 8")
	reply := agent_defaults_daemon_handle_op("agent_defaults_set", ct_obj(`{"agent":"claude","auto_compact":150000}`))
	testing.expect(t, strings.contains(reply, `"auto_compact":150000`), reply)
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(150_000))
	testing.expect_value(t, agent_defaults_extra_args(.Claude), "--max-turns 8")
	testing.expect_value(t, agent_defaults_effective_extra_key(.Claude, ""), "--max-turns 8") // a new threshold doesn't hold back a steer
	_ = agent_defaults_daemon_handle_op("agent_defaults_set", ct_obj(`{"agent":"claude","effort":"default"}`))
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(150_000))

	// The file: read back, absent in an older one, and a bad value is Auto.
	text := agent_defaults_encode_test()
	testing.expect(t, strings.contains(text, `"auto_compact":150000`), text)
	agent_defaults_reset_test()
	agent_defaults_decode_test(text)
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(150_000))
	agent_defaults_decode_test(`{"claude":{"auto_compact":5000}}`)
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(0))
	agent_defaults_decode_test(`{"claude":{"extra_args":"--x"}}`)
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(0))
	agent_defaults_set_auto_compact(.Codex, 200_000)
	testing.expect_value(t, agent_defaults_auto_compact(.Codex), i64(0))
}

@(test)
test_context_client_keeps_parts_between_counts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th: Store_Thread
	defer delete(th.ctx_parts)
	ctx_client_apply(&th, ct_obj(`{"ev":"context","used":100,"window":200,"parts":"total\t100\t200\t0\nused\tmessages\t100\t0\tMessages"}`))
	b, ok := ctx_breakdown_read(th.ctx_parts)
	testing.expect(t, ok && b.parts[0].tokens == 100)
	ctx_client_apply(&th, ct_obj(`{"ev":"context","used":120,"window":200}`))
	testing.expect_value(t, th.ctx_used_tokens, i64(120))
	testing.expect(t, len(th.ctx_parts) > 0)
	ctx_client_apply(&th, ct_obj(`{"ev":"context","used":120,"window":0,"parts":""}`))
	testing.expect_value(t, th.ctx_parts, "")
}
