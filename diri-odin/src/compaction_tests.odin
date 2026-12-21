package diri

import "core:strings"
import "core:testing"

// Real `claude -p --resume <id> --input-format stream-json --output-format stream-json --verbose`
// output (Claude Code 2.1.353) for a "/compact" message, without hook, rate-limit and
// partial-message lines; the summary text is shortened.
FIXTURE_CLAUDE_COMPACT :: #load("testdata/claude_compact.jsonl", string)

@(private = "file")
Compact_Test :: struct {
	d: Daemon,
}

@(private = "file")
compact_test_begin :: proc(c: ^Compact_Test, prompt: string, provider := Agent_Provider.Claude) -> (th: ^Store_Thread, job: ^Daemon_Job) {
	c.d.listen_fd = -1
	store_state_init(&c.d.state)
	append(&c.d.state.threads, Store_Thread{id = strings.clone("t-compact"), title = strings.clone("Compact"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, running = true})
	th = &c.d.state.threads[0]
	th.ctx_used_tokens = 30990
	th.ctx_window_tokens = 200000
	append(&th.messages, Store_Message{from_user = true, text = strings.clone(prompt), jid = strings.clone("m-c")})
	append(&th.messages, Store_Message{text = strings.clone(""), model_id = strings.clone("claude-opus-5-5"), jid = strings.clone("m-c.a")})
	append(&c.d.jobs, Daemon_Job{thread_id = strings.clone("t-compact"), msg_idx = 1, provider = provider, model_id = strings.clone("claude-opus-5-5"), stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	job = &c.d.jobs[0]
	return
}

@(private = "file")
compact_test_end :: proc(c: ^Compact_Test) {
	for &j in c.d.jobs do daemon_job_destroy(&j)
	delete(c.d.jobs)
	store_state_destroy(&c.d.state)
}

@(private = "file")
compact_test_feed :: proc(c: ^Compact_Test, text: string) {
	rest := text
	for line in strings.split_lines_iterator(&rest) do daemon_process_job_line(&c.d, &c.d.jobs[0], line)
}

@(test)
test_compaction_claude_manual_fixture :: proc(t: ^testing.T) {
	c: Compact_Test
	defer compact_test_end(&c)
	th, _ := compact_test_begin(&c, "/compact")

	// Step by step: running while it compacts, then the result in the same place.
	rest := FIXTURE_CLAUDE_COMPACT
	first, _ := strings.split_lines_iterator(&rest)
	daemon_process_job_line(&c.d, &c.d.jobs[0], first)
	msg := &th.messages[1]
	testing.expect_value(t, len(msg.steps), 1)
	if len(msg.steps) == 1 {
		testing.expect_value(t, msg.steps[0], COMPACTING_LABEL)
		testing.expect_value(t, step_meta_at(msg.steps[:], msg.step_meta[:], 0).status, Step_Status.Running)
	}
	compact_test_feed(&c, rest)

	msg = &th.messages[1]
	testing.expect_value(t, strings.join(msg.steps[:], "|", context.temp_allocator), "Compacted the conversation · 31k → 9.1k tokens")
	if len(msg.steps) == 1 do testing.expect_value(t, step_meta_at(msg.steps[:], msg.step_meta[:], 0).status, Step_Status.Done)
	// The reply says the result; the summary and the "<local-command-stdout>" echo are the CLI's.
	testing.expect_value(t, msg.text, "Compacted the conversation · 31k → 9.1k tokens")
	testing.expect_value(t, th.ctx_used_tokens, i64(9106))
	testing.expect_value(t, th.last_error, "")
}

// Claude compacts on its own in the middle of a turn: the step sits between the work before and
// after, and the reply text is untouched.
@(test)
test_compaction_claude_auto_mid_turn :: proc(t: ^testing.T) {
	c: Compact_Test
	defer compact_test_end(&c)
	th, _ := compact_test_begin(&c, "Refactor the parser")
	compact_test_feed(&c,
		`{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Reading the parser first."}},"parent_tool_use_id":null}
{"type":"system","subtype":"status","status":"compacting","session_id":"s"}
{"type":"system","subtype":"status","status":null,"compact_result":"success","session_id":"s"}
{"type":"system","subtype":"compact_boundary","session_id":"s","compact_metadata":{"trigger":"auto","pre_tokens":182400,"post_tokens":12100}}
{"type":"system","subtype":"status","status":"compacting","session_id":"s","parent_tool_use_id":"toolu_sub"}
{"type":"stream_event","event":{"type":"message_start"},"parent_tool_use_id":null}
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Done."}},"parent_tool_use_id":null}`)
	msg := &th.messages[1]
	labels := strings.join(msg.steps[:], "|", context.temp_allocator)
	testing.expect(t, strings.contains(labels, "Compacted the conversation · 182k → 12k tokens"), labels)
	testing.expect(t, !strings.contains(labels, COMPACTING_LABEL), labels) // a subagent's compaction is not shown
	testing.expect(t, strings.has_suffix(msg.text, "Done.") && !strings.contains(msg.text, "Compacted"), msg.text) // not asked: the reply's words only
	testing.expect_value(t, th.ctx_used_tokens, i64(12100))
}

@(test)
test_compaction_claude_failed :: proc(t: ^testing.T) {
	c: Compact_Test
	defer compact_test_end(&c)
	th, _ := compact_test_begin(&c, "/compact")
	compact_test_feed(&c,
		`{"type":"system","subtype":"status","status":"compacting","session_id":"s"}
{"type":"system","subtype":"status","status":null,"compact_result":"failed","session_id":"s"}`)
	msg := &th.messages[1]
	testing.expect_value(t, strings.join(msg.steps[:], "|", context.temp_allocator), COMPACT_FAILED_LABEL)
	if len(msg.steps) == 1 do testing.expect_value(t, step_meta_at(msg.steps[:], msg.step_meta[:], 0).status, Step_Status.Failed)
	testing.expect_value(t, msg.text, COMPACT_FAILED_LABEL)
	testing.expect_value(t, th.ctx_used_tokens, i64(30990)) // nothing was freed
}

@(test)
test_compaction_done_label :: proc(t: ^testing.T) {
	testing.expect_value(t, compaction_done_label(182400, 12100), "Compacted the conversation · 182k → 12k tokens")
	testing.expect_value(t, compaction_done_label(0, 9000), COMPACTED_LABEL)
	testing.expect_value(t, compaction_done_label(9000, 0), COMPACTED_LABEL)
	testing.expect_value(t, compaction_done_label(9000, 9000), COMPACTED_LABEL) // nothing to show
	testing.expect_value(t, compaction_done_label(1_250_000, 40_000), "Compacted the conversation · 1.2M → 40k tokens")
}

@(test)
test_compaction_codex_command :: proc(t: ^testing.T) {
	testing.expect(t, codex_is_compact_command("/compact"))
	testing.expect(t, codex_is_compact_command("  /COMPACT \n"))
	testing.expect(t, !codex_is_compact_command("/compact now please"))
	testing.expect(t, !codex_is_compact_command("please /compact"))
	testing.expect(t, !codex_is_compact_command("/compactor"))
}

@(test)
test_compaction_was_asked :: proc(t: ^testing.T) {
	th: Store_Thread
	defer delete(th.messages)
	append(&th.messages, Store_Message{from_user = true}, Store_Message{})
	for text in ([?]string{"/compact", " /Compact\n", "/compact keep the API notes"}) {
		th.messages[0].text = text
		testing.expectf(t, compaction_was_asked(&th, 1), "%q", text)
	}
	for text in ([?]string{"/compactor", "please /compact", ""}) {
		th.messages[0].text = text
		testing.expectf(t, !compaction_was_asked(&th, 1), "%q", text)
	}
	testing.expect(t, !compaction_was_asked(&th, 0), "no message before")
}
