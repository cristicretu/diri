package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// What the unified `grok` CLI (2.0.31) really prints, read by the code that reads it in a chat.

GROK_STREAM :: #load("testdata/grok_stream.jsonl", string) // `grok -p --output-format streaming-json`, one turn with two tools

@(test)
test_grok_models_text_is_not_sentences :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	testing.expect(t, models_parse_grok_models_text("You are logged in with cursor.com.\n\nDefault model: grok-4.7\n\nAvailable models:\n  * grok-4.7 (default)\n", &out, context.temp_allocator))
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].id, "grok-4.7")
		testing.expect(t, out[0].listed)
	}
	clear(&out)
	for said in ([?]string{
		"You are not logged in.\nRun grok login to sign in.\n",
		"Default model: grok-4.7\n",
		"Error: couldn't reach the server\n",
		"Available models:\n\nNone. Check your plan.\n",
	}) {
		testing.expectf(t, !models_parse_grok_models_text(said, &out, context.temp_allocator), "%q listed %v", said, out[:])
	}
	signed_out := "You are not authenticated.\n\nDefault model: default\n\nAvailable models:\n  * default (default)\n"
	testing.expect(t, models_grok_signed_out(signed_out) && !models_parse_grok_models_text(signed_out, &out, context.temp_allocator))
	// Every other way a list was read still is.
	testing.expect(t, models_parse_grok_models_text("auto\ngrok-4.7\tGrok 4.7\n- composer-2.5 - Composer 2.5 (current)\n", &out, context.temp_allocator))
	testing.expect_value(t, len(out), 3)
}

// 2.0.x saved the sentences. They go when the list is read back, and the CLI is asked again.
@(test)
test_grok_saved_sentences_are_dropped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := `{"version":2,"fetched_at":1798802902,"providers":{"grok":{"status":"ok","fetched_at":1798802902,"account":"3a","cli":"cf","models":[` +
		`{"id":"You","label":"are logged in with cursor.com.","short":"x","listed":true},{"id":"Default","label":"model: grok-4.7","short":"x","listed":true},{"id":"grok-4.7","label":"grok-4.7","short":"grok-4.7","listed":true}]}}}`
	b, ok := models_cache_decode(saved, context.temp_allocator)
	testing.expect(t, ok)
	if !ok do return
	n := 0
	for i in 0 ..< b.count do if b.specs[i].provider == .Grok && !model_is_cli_default(b.specs[i].id) {
		n += 1
		testing.expect_value(t, b.specs[i].id, "grok-4.7")
	}
	testing.expect_value(t, n, 1)
	_, ask := models_due(.Ok, b.src[.Grok], Model_Look{account = 0x3a, cli = 0xcf}, false, false, 1798802910, 0)
	testing.expect(t, ask)
}

@(test)
test_grok_stream_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("grok-stream-test"), title = strings.clone("Grok"), model_id = strings.clone("grok-4.7"), group_idx = -1, running = true})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone(""), model_id = strings.clone("grok-4.7"), jid = strings.clone("m-g")})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("grok-stream-test"), provider = .Grok, model_id = strings.clone("grok-4.7"), stdout_fd = -1, stderr_fd = -1, stdin_fd = -1, pid = -1})
	defer {
		daemon_job_destroy(&d.jobs[0])
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	rest := GROK_STREAM
	for line in strings.split_lines_iterator(&rest) do daemon_process_job_line(&d, &d.jobs[0], line)

	th := &d.state.threads[0]
	msg := &th.messages[0]
	testing.expectf(t, strings.contains(msg.text, "hello"), "reply: %q", msg.text)
	testing.expect_value(t, th.grok_sid, "06694a7f-7dda-4c19-b34c-46f23d1a9a18")
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.ctx_used_tokens, i64(0)) // two model calls added up are not the context

	thoughts, tools := 0, 0
	for s, i in msg.steps {
		m := step_meta_at(msg.steps[:], msg.step_meta[:], i)
		testing.expectf(t, m.status != .Running, "%q never ended", s)
		#partial switch m.kind {
		case .Thinking:
			thoughts += 1
			testing.expectf(t, len(strings.fields(s, context.temp_allocator)) > 3, "a thought of one word: %q", s)
		case .Read:
			tools += 1
			testing.expect_value(t, s, "Read project/a.txt")
		case .Command:
			tools += 1
			testing.expect_value(t, s, "Run ls -la")
			testing.expect(t, m.has_exit && m.exit_code == 0)
			det, ok := tool_detail_get("grok-stream-test", 0, i)
			testing.expect(t, ok && strings.contains(det.output, "a.txt"))
		}
	}
	testing.expectf(t, tools == 2 && thoughts >= 1 && thoughts <= 2, "%d tools, %d thoughts: %v", tools, thoughts, msg.steps[:])
}

@(test)
test_grok_stream_edges :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ev, ok := parse_provider_stream_line(.Grok, `{"type":"tool_call","toolCallId":"c1","title":"search_replace","kind":"edit","status":"pending","toolName":"search_replace","rawInput":{"file_path":"/p/src/a.odin","old_string":"x","new_string":"y\nz"},"content":[],"locations":[]}`)
	testing.expect(t, ok && ev.tool_use_count == 1)
	testing.expect_value(t, ev.tool_uses[0].label, "Edited src/a.odin")
	testing.expect_value(t, ev.tool_uses[0].detail.new_text, "y\nz")
	ev, ok = parse_provider_stream_line(.Grok, `{"type":"tool_call_update","toolCallId":"c1","status":"failed","content":[{"type":"content","content":{"type":"text","text":"no such file"}}]}`)
	testing.expect(t, ok && ev.tool_result_count == 1 && ev.tool_results[0].is_error && ev.tool_results[0].output == "no such file")

	limit := `{"type":"error","message":"You've hit your usage limit: Premium gives you more Agent usage, plus Grok Bot, Grok, and X.","cwd":"/p"}`
	hit, swallow := limit_scan_line(.Grok, limit, 1798803000)
	testing.expect(t, hit.hit && swallow)

	// A message that starts with "-" is a message, not a flag.
	argv := grok_remote_argv(Model_Spec{id = "grok-4.7", provider = .Grok}, "", "- fix the tests", nil, .Full, .Unified)
	n := len(argv)
	testing.expect(t, n > 2 && string(argv[n - 2]) == "--" && string(argv[n - 1]) == "- fix the tests")

	used, _, _, counted := grok_stream_usage(`{"type":"end","num_turns":1,"usage":{"input_tokens":30595,"output_tokens":111,"cache_read_input_tokens":4096}}`)
	testing.expect(t, counted && used == 34691)
}

@(test)
test_grok_session_usage_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := fmt.tprintf("%s/../build/test-homes/grok-usage-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	defer wl_remove_tree(home)
	dir := fmt.tprintf("%s/.grok/agent-host/sessions/s1", home)
	testing.expect(t, os.make_directory_all(dir) == nil)
	turn :: `{{"turnNumber":%d,"endedAt":"2027-01-01T11:3%d:46.597984+00:00","turnId":"t%d","inputTokens":69138,"outputTokens":160,"cachedReadTokens":36992,"modelCalls":2,"modelUsage":{{"grok-4.7":{{"inputTokens":69138,"outputTokens":160,"cachedReadTokens":36992,"modelCalls":2}}}}}}`
	one, two := fmt.tprintf(turn, 1, 0, 1), fmt.tprintf(turn, 2, 1, 2)
	path := fmt.tprintf("%s/usage.json", dir)
	now := i64(1_798_803_046)
	for turns, i in ([2]string{one, fmt.tprintf("%s,%s", one, two)}) { // the file is written again after each turn
		_ = os.write_entire_file(path, fmt.tprintf(`{{"sessionId":"s1","turns":[%s]}}`, turns))
		seen := make(Usage_Seen, 16, context.temp_allocator)
		b: Usage_Bucket
		usage_scan_grok_sessions(home, now - 86400, &seen, &b, nil, nil)
		testing.expect_value(t, b.input_tokens, i64(69138 - 36992) * i64(i + 1))
		testing.expect_value(t, b.output_tokens, i64(160) * i64(i + 1))
	}
	// With the account's billed events these turns are already counted.
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.write_entire_file(fmt.tprintf("%s/.diri-odin/%s", home, GROK_BILLED_CACHE_FILE), "{}")
	seen := make(Usage_Seen, 16, context.temp_allocator)
	b: Usage_Bucket
	usage_scan_grok_sessions(home, now - 86400, &seen, &b, nil, nil)
	testing.expect_value(t, b.turns, 0)
}
