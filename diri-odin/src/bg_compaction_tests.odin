package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Hermetic tests for non-blocking Claude background compaction (`bg_compaction.odin`).
// Every test runs in its own scratch directory with a fake Claude CLI script and real JSONL
// transcript fixtures; nothing touches the developer's `~/.claude` or real Claude CLI.

@(private = "file")
bg_test_dir :: proc(tag: string) -> string {
	dir := fmt.aprintf("/tmp/diri-bg-compact-%s-%d-%d", tag, diri_getpid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
bg_test_rm :: proc(path: string) {
	when ODIN_OS != .Windows {
		if len(path) == 0 || !strings.has_prefix(path, "/tmp/diri-bg-compact-") do return
		argv := [?]cstring{cstring("/bin/rm"), cstring("-rf"), strings.clone_to_cstring(path, context.temp_allocator), nil}
		pid, o, e: i32 = -1, -1, -1
		if diri_proc_spawn_argv(raw_data(argv[:]), "", &pid, &o, &e) == 0 {
			if o >= 0 do diri_fd_close(o)
			if e >= 0 do diri_fd_close(e)
			ec: i32 = 0
			for _ in 0 ..< 200 {
				if diri_proc_wait_nonblock(pid, &ec) != 0 do break
				diri_sleep_ms(5)
			}
		}
	}
}

@(private = "file")
bg_test_write_file :: proc(path, content: string, exec := false) -> bool {
	if sl := strings.last_index_byte(path, '/'); sl > 0 {
		_ = os.make_directory_all(path[:sl])
	}
	if os.write_entire_file(path, transmute([]u8)content) != nil do return false
	when ODIN_OS != .Windows {
		if exec {
			argv := [?]cstring{cstring("/bin/chmod"), cstring("+x"), strings.clone_to_cstring(path, context.temp_allocator), nil}
			pid, o, e: i32 = -1, -1, -1
			if diri_proc_spawn_argv(raw_data(argv[:]), "", &pid, &o, &e) == 0 {
				if o >= 0 do diri_fd_close(o)
				if e >= 0 do diri_fd_close(e)
				ec: i32 = 0
				for _ in 0 ..< 200 {
					if diri_proc_wait_nonblock(pid, &ec) != 0 do break
					diri_sleep_ms(5)
				}
			}
		}
	}
	return true
}

@(private = "file")
bg_test_source_jsonl :: proc(sid: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		`{{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"%s","message":{{"role":"user","content":"Audit the streaming parser"}}}}` + "\n" +
		`{{"type":"assistant","uuid":"a1","parentUuid":"u1","sessionId":"%s","message":{{"id":"m1","role":"assistant","stop_reason":"tool_use","content":[{{"type":"tool_use","id":"tu1","name":"Read","input":{{"file_path":"/w/parser.odin"}}}}]}}}}` + "\n" +
		`{{"type":"user","uuid":"u2","parentUuid":"a1","sessionId":"%s","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"tu1","content":"ok"}}]}} }}` + "\n" +
		`{{"type":"assistant","uuid":"a2","parentUuid":"u2","sessionId":"%s","message":{{"id":"m2","role":"assistant","stop_reason":"end_turn","content":[{{"type":"text","text":"Parser audit complete."}}]}}}}` + "\n",
		sid, sid, sid, sid,
		allocator = allocator,
	)
}

@(private = "file")
bg_test_fork_jsonl :: proc(src_sid, fork_sid: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		`{{"type":"assistant","uuid":"fa2","parentUuid":null,"sessionId":"%s","forkedFrom":{{"sessionId":"%s","messageUuid":"a2"}},"message":{{"id":"m2","role":"assistant","stop_reason":"end_turn","content":[{{"type":"text","text":"Parser audit complete."}}]}}}}` + "\n" +
		`{{"type":"system","subtype":"compact_boundary","uuid":"cb1","parentUuid":null,"logicalParentUuid":"fa2","sessionId":"%s","compactMetadata":{{"trigger":"manual","preTokens":164200,"postTokens":12400}}}}` + "\n" +
		`{{"type":"user","uuid":"cs1","parentUuid":"cb1","sessionId":"%s","isCompactSummary":true,"message":{{"role":"user","content":"Summary of parser audit."}}}}` + "\n",
		fork_sid, src_sid, fork_sid, fork_sid,
		allocator = allocator,
	)
}

@(private = "file")
bg_test_reap_all :: proc(d: ^Daemon, wait_ms := 2000) {
	deadline := live_now_ms() + i64(wait_ms)
	for len(d.reap_pids) > 0 && live_now_ms() < deadline {
		i := 0
		for i < len(d.reap_pids) {
			ec: i32 = 0
			if diri_proc_wait_nonblock(d.reap_pids[i], &ec) != 0 {
				ordered_remove(&d.reap_pids, i)
			} else {
				i += 1
			}
		}
		if len(d.reap_pids) > 0 do diri_sleep_ms(10)
	}
}

@(private = "file")
bg_test_daemon_destroy :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 && !j.exited {
			diri_proc_kill_group(j.pid)
			ec: i32 = 0
			if diri_proc_wait_nonblock(j.pid, &ec) == 0 do append(&d.reap_pids, j.pid)
		}
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	bg_compact_drop(d)
	bg_test_reap_all(d)
	delete(d.reap_pids); delete(d.reap_hard)
	for &u in d.closed_undo do store_thread_destroy(&u.thread)
	delete(d.closed_undo)
	for rid in d.closed_redo do delete(rid)
	delete(d.closed_redo)
	turn_resume_daemon_destroy(&d.turn_resume)
	store_state_destroy(&d.state)
}

@(private = "file")
bg_test_make_thread :: proc(d: ^Daemon, tid, sid, cwd: string, used, win: i64) -> int {
	th := Store_Thread{
		id                = strings.clone(tid),
		title             = strings.clone("Background compact test"),
		cwd               = strings.clone(cwd),
		model_id          = strings.clone("claude-opus-5-5"),
		claude_sid        = strings.clone(sid),
		last_provider     = .Claude,
		group_idx         = -1,
		ctx_used_tokens   = used,
		ctx_window_tokens = win,
		ctx_parts         = strings.clone("total\t164200\t200000\t0\nused\tmessages\t140000\t0\tMessages"),
	}
	append(&th.messages,
		Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Audit the streaming parser"), jid = strings.clone("m-1")},
		Store_Message{from_user = false, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Parser audit complete."), jid = strings.clone("m-1.a")},
	)
	append(&d.state.threads, th)
	return len(d.state.threads) - 1
}

// ── 1. Threshold & eligibility rules ─────────────────────────────────────────

@(test)
test_bg_compact_threshold_trigger :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, bg_compact_threshold(0), i64(0))
	testing.expect_value(t, bg_compact_threshold(200_000), i64(150_000)) // 75%
	testing.expect_value(t, bg_compact_threshold(1_000_000), i64(750_000)) // 75%
	testing.expect_value(t, bg_compact_threshold(150_000), i64(110_000)) // before Claude's 117k
	testing.expect_value(t, bg_compact_threshold(100_000), i64(60_000)) // before Claude's 67k
	testing.expect_value(t, bg_compact_threshold(10_000), i64(7_500)) // 75%

	th := Store_Thread{ctx_used_tokens = 149_999, ctx_window_tokens = 200_000}
	testing.expect(t, !bg_compact_over_threshold(&th, 0), "below 75% should not trigger")
	th.ctx_used_tokens = 150_000
	testing.expect(t, bg_compact_over_threshold(&th, 0), "at 75% should trigger")

	// --autocompact 100k tightens the effective window even when ctx_window_tokens is 200k.
	th.ctx_used_tokens = 59_999
	testing.expect(t, !bg_compact_over_threshold(&th, 100_000), "below 60k on 100k window")
	th.ctx_used_tokens = 60_000
	testing.expect(t, bg_compact_over_threshold(&th, 100_000), "at 60k on 100k window")

	// Prompt recognition for explicit /compact.
	testing.expect(t, bg_compact_is_compact_prompt("/compact"))
	testing.expect(t, bg_compact_is_compact_prompt("  /COMPACT focus on parser\n"))
	testing.expect(t, !bg_compact_is_compact_prompt("/compactor"))
	testing.expect(t, !bg_compact_is_compact_prompt("please run /compact"))

	// Settings opt-out (`precomputeCompactionEnabled: false`) is respected.
	root := bg_test_dir("settings")
	defer { bg_test_rm(root); delete(root) }
	claude_dir := fmt.tprintf("%s/claude", root)
	cwd := fmt.tprintf("%s/proj", root)
	_ = os.make_directory_all(claude_dir)
	_ = os.make_directory_all(cwd)
	g_bg_compact_claude_dir = claude_dir
	defer g_bg_compact_claude_dir = ""

	testing.expect(t, !bg_compact_disabled_in_settings(cwd), "enabled by default")
	testing.expect(t, bg_test_write_file(fmt.tprintf("%s/settings.json", claude_dir), `{"precomputeCompactionEnabled":false}`))
	testing.expect(t, bg_compact_disabled_in_settings(cwd), "user settings false disables")
	testing.expect(t, bg_test_write_file(fmt.tprintf("%s/.claude/settings.local.json", cwd), `{"precomputeCompactionEnabled":true}`))
	testing.expect(t, !bg_compact_disabled_in_settings(cwd), "project local true overrides user false")
}

// ── 2. Transcript cut-point & fork validation ────────────────────────────────

@(test)
test_bg_compact_transcript_validation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := bg_test_dir("transcript")
	defer { bg_test_rm(root); delete(root) }

	// Valid chain with tool_use + tool_result + completed assistant turn.
	good := fmt.tprintf("%s/good.jsonl", root)
	testing.expect(t, bg_test_write_file(good, bg_test_source_jsonl("sess-good")))
	snap := bg_compact_inspect_transcript(good)
	testing.expect(t, snap.valid, "valid transcript")
	testing.expect_value(t, snap.cut_uuid, "a2")
	testing.expect(t, bg_compact_digest_matches(good, snap.size, snap.sha256), "digest matches unmodified file")

	// Appending a single byte invalidates the digest.
	testing.expect(t, bg_test_write_file(good, fmt.tprintf("%s\n", bg_test_source_jsonl("sess-good"))))
	testing.expect(t, !bg_compact_digest_matches(good, snap.size, snap.sha256), "digest detects append")

	// Malformed JSON line -> rejected.
	bad_json := fmt.tprintf("%s/bad_json.jsonl", root)
	testing.expect(t, bg_test_write_file(bad_json, fmt.tprintf("%s{not valid json\n", bg_test_source_jsonl("sess-bad"))))
	testing.expect(t, !bg_compact_inspect_transcript(bad_json).valid, "malformed JSON rejected")

	// Dangling unanswered tool_use -> rejected.
	open_tool := fmt.tprintf("%s/open_tool.jsonl", root)
	testing.expect(t, bg_test_write_file(open_tool,
		`{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"s1","message":{"role":"user","content":"hi"}}` + "\n" +
		`{"type":"assistant","uuid":"a1","parentUuid":"u1","sessionId":"s1","message":{"id":"m1","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu9","name":"Bash","input":{}}]}}` + "\n",
	))
	testing.expect(t, !bg_compact_inspect_transcript(open_tool).valid, "unanswered tool_use rejected")

	// Broken parentUuid chain -> rejected.
	broken_chain := fmt.tprintf("%s/broken.jsonl", root)
	testing.expect(t, bg_test_write_file(broken_chain,
		`{"type":"user","uuid":"u1","parentUuid":"missing-parent","sessionId":"s1","message":{"role":"user","content":"hi"}}` + "\n" +
		`{"type":"assistant","uuid":"a1","parentUuid":"u1","sessionId":"s1","message":{"id":"m1","role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"ok"}]}}` + "\n",
	))
	testing.expect(t, !bg_compact_inspect_transcript(broken_chain).valid, "broken parent chain rejected")

	// Valid compacted fork transcript.
	fork_ok := fmt.tprintf("%s/fork_ok.jsonl", root)
	testing.expect(t, bg_test_write_file(fork_ok, bg_test_fork_jsonl("sess-good", "sess-fork")))
	testing.expect(t, bg_compact_validate_fork_transcript(fork_ok, "sess-good", "a2"), "valid compacted fork accepted")
	testing.expect(t, !bg_compact_validate_fork_transcript(fork_ok, "sess-good", "wrong-cut"), "mismatched cut uuid rejected")

	// Fork missing isCompactSummary -> rejected.
	fork_no_sum := fmt.tprintf("%s/fork_no_sum.jsonl", root)
	testing.expect(t, bg_test_write_file(fork_no_sum,
		`{"type":"system","subtype":"compact_boundary","uuid":"cb1","parentUuid":null,"sessionId":"sf"}` + "\n",
	))
	testing.expect(t, !bg_compact_validate_fork_transcript(fork_no_sum, "sess-good", ""), "fork without summary rejected")

	// Fork that already has a real assistant reply after compaction (someone opened it externally) -> rejected.
	fork_used := fmt.tprintf("%s/fork_used.jsonl", root)
	testing.expect(t, bg_test_write_file(fork_used, fmt.tprintf("%s%s\n",
		bg_test_fork_jsonl("sess-good", "sess-fork"),
		`{"type":"assistant","uuid":"a9","parentUuid":"cs1","sessionId":"sess-fork","message":{"id":"m9","role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Extra work"}]}}`,
	)))
	testing.expect(t, !bg_compact_validate_fork_transcript(fork_used, "sess-good", "a2"), "externally used fork rejected")
}

// ── 3. End-to-end cut-point match & seamless swap ────────────────────────────

@(test)
test_bg_compact_cut_point_match_and_swap :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	root := bg_test_dir("swap")
	defer { bg_test_rm(root); delete(root) }

	claude_dir := fmt.tprintf("%s/claude", root)
	cwd := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(cwd)
	proj_dir := fmt.tprintf("%s/projects/%s", claude_dir, dup_claude_project_dir(cwd))
	_ = os.make_directory_all(proj_dir)

	src_sid := "sess-src-100"
	fork_sid := "sess-fork-200"
	src_path := fmt.tprintf("%s/%s.jsonl", proj_dir, src_sid)
	fork_path := fmt.tprintf("%s/%s.jsonl", proj_dir, fork_sid)
	testing.expect(t, bg_test_write_file(src_path, bg_test_source_jsonl(src_sid)))

	log_path := fmt.tprintf("%s/calls.log", root)
	fake_bin := fmt.tprintf("%s/fake-claude.py", root)
	script := fmt.tprintf(`#!/usr/bin/env python3
import json, os, sys
argv = sys.argv[1:]
with open(%q, "a") as f:
    f.write(" ".join(argv) + "\n")
line = sys.stdin.readline()
if "--fork-session" in argv:
    with open(%q, "w") as f:
        f.write(%q)
    print(json.dumps({{"type":"system","subtype":"init","session_id":%q}}), flush=True)
    print(json.dumps({{"type":"system","subtype":"status","status":"compacting","session_id":%q}}), flush=True)
    print(json.dumps({{"type":"system","subtype":"compact_boundary","session_id":%q,"compact_metadata":{{"trigger":"manual","pre_tokens":164200,"post_tokens":12400}}}}), flush=True)
    print(json.dumps({{"type":"result","subtype":"success","is_error":False,"session_id":%q,"result":""}}), flush=True)
    # Wait for stdin EOF cleanly like Claude Code does.
    sys.stdin.read()
    sys.exit(0)
# Normal resumed turn on the compacted fork.
sid = argv[argv.index("--resume") + 1] if "--resume" in argv else "new"
print(json.dumps({{"type":"system","subtype":"init","session_id":sid}}), flush=True)
print(json.dumps({{"type":"stream_event","event":{{"type":"content_block_delta","index":0,"delta":{{"type":"text_delta","text":"Continued seamlessly."}}}},"parent_tool_use_id":None}}), flush=True)
print(json.dumps({{"type":"result","subtype":"success","is_error":False,"session_id":sid,"result":"Continued seamlessly."}}), flush=True)
`, log_path, fork_path, bg_test_fork_jsonl(src_sid, fork_sid), fork_sid, fork_sid, fork_sid, fork_sid)
	testing.expect(t, bg_test_write_file(fake_bin, script, exec = true))

	g_bg_compact_claude_dir = claude_dir
	g_bg_compact_test_bin = fake_bin
	g_ask_agent_bin_override[.Claude] = fake_bin
	defer {
		g_bg_compact_claude_dir = ""
		g_bg_compact_test_bin = ""
		g_ask_agent_bin_override[.Claude] = ""
	}

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer bg_test_daemon_destroy(&d)

	tidx := bg_test_make_thread(&d, "t-swap", src_sid, cwd, 164_200, 200_000)

	// Start background compaction while thread is idle above threshold.
	testing.expect(t, bg_compact_maybe_start(&d, tidx), "bg compact should start at 82% usage")
	testing.expect_value(t, len(d.bg_compacts), 1)
	testing.expect_value(t, d.bg_compacts[0].status, Bg_Compact_Status.Running)
	// Thread itself is NOT blocked or mutated while compacting in the background.
	testing.expect(t, !d.state.threads[tidx].running, "thread stays idle while bg compact runs")
	testing.expect_value(t, d.state.threads[tidx].claude_sid, src_sid)

	// Poll until background worker finishes and promotes to .Ready.
	deadline := live_now_ms() + 5000
	for live_now_ms() < deadline {
		bg_compact_tick(&d)
		if len(d.bg_compacts) == 1 && d.bg_compacts[0].status == .Ready do break
		diri_sleep_ms(10)
	}
	if !testing.expect(t, len(d.bg_compacts) == 1 && d.bg_compacts[0].status == .Ready, "bg compact promoted to Ready") do return
	testing.expect_value(t, d.bg_compacts[0].fork_sid, fork_sid)
	testing.expect_value(t, d.bg_compacts[0].pre_tokens, i64(164_200))
	testing.expect_value(t, d.bg_compacts[0].post_tokens, i64(12_400))
	testing.expect_value(t, d.state.threads[tidx].claude_sid, src_sid) // not swapped until next turn

	// User sends next turn: seamless swap + step + immediate context drop!
	spec := model_spec_by_id("claude-opus-5-5")
	daemon_launch_thread_turn(&d, tidx, spec, "Now add the benchmarks", cwd, nil, false)

	th := &d.state.threads[tidx]
	testing.expect_value(t, th.claude_sid, fork_sid)
	testing.expect_value(t, th.ctx_used_tokens, i64(12_400))
	testing.expect_value(t, th.ctx_parts, "")
	testing.expect_value(t, len(d.bg_compacts), 0)
	testing.expect(t, os.exists(fork_path), "swapped fork transcript must be kept on disk")

	// The new assistant reply already has Diri's clean compaction step.
	reply := &th.messages[len(th.messages) - 1]
	testing.expect_value(t, len(reply.steps), 1)
	if len(reply.steps) == 1 {
		testing.expect_value(t, reply.steps[0], "Compacted the conversation · 164k → 12k tokens")
		testing.expect_value(t, step_meta_at(reply.steps[:], reply.step_meta[:], 0).status, Step_Status.Done)
	}

	// Drain the launched turn to completion and verify both CLI invocations.
	deadline = live_now_ms() + 5000
	for len(d.jobs) > 0 && live_now_ms() < deadline {
		daemon_poll_jobs(&d)
		diri_sleep_ms(10)
	}
	testing.expect_value(t, len(d.jobs), 0)
	testing.expect_value(t, d.state.threads[tidx].messages[len(d.state.threads[tidx].messages) - 1].text, "Continued seamlessly.")

	log_bytes, lerr := os.read_entire_file_from_path(log_path, context.temp_allocator)
	testing.expect(t, lerr == nil, "calls.log readable")
	lines := strings.split_lines(strings.trim_space(string(log_bytes)), context.temp_allocator)
	testing.expect_value(t, len(lines), 2)
	if len(lines) == 2 {
		testing.expect(t, strings.contains(lines[0], fmt.tprintf("--resume %s --fork-session", src_sid)), lines[0])
		testing.expect(t, strings.contains(lines[0], `"precomputeCompactionEnabled":false`), lines[0])
		testing.expect(t, strings.contains(lines[1], fmt.tprintf("--resume %s", fork_sid)) && !strings.contains(lines[1], "--fork-session"), lines[1])
	}
}

// ── 4. Stale invalidation (mid-compaction send, external edit, explicit /compact)

@(test)
test_bg_compact_stale_invalidation_mid_compaction :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	root := bg_test_dir("stale")
	defer { bg_test_rm(root); delete(root) }

	claude_dir := fmt.tprintf("%s/claude", root)
	cwd := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(cwd)
	proj_dir := fmt.tprintf("%s/projects/%s", claude_dir, dup_claude_project_dir(cwd))
	_ = os.make_directory_all(proj_dir)

	src_sid := "sess-src-300"
	fork_sid := "sess-fork-301"
	src_path := fmt.tprintf("%s/%s.jsonl", proj_dir, src_sid)
	fork_path := fmt.tprintf("%s/%s.jsonl", proj_dir, fork_sid)
	testing.expect(t, bg_test_write_file(src_path, bg_test_source_jsonl(src_sid)))

	// Case A: slow background compaction — user sends a new message BEFORE it finishes.
	slow_bin := fmt.tprintf("%s/slow-claude.py", root)
	slow_script := fmt.tprintf(`#!/usr/bin/env python3
import json, sys, time
argv = sys.argv[1:]
sys.stdin.readline()
if "--fork-session" in argv:
    print(json.dumps({{"type":"system","subtype":"init","session_id":%q}}), flush=True)
    time.sleep(30)
    sys.exit(0)
sid = argv[argv.index("--resume") + 1] if "--resume" in argv else "new"
print(json.dumps({{"type":"result","subtype":"success","is_error":False,"session_id":sid,"result":"Immediate reply"}}), flush=True)
`, fork_sid)
	testing.expect(t, bg_test_write_file(slow_bin, slow_script, exec = true))

	g_bg_compact_claude_dir = claude_dir
	g_bg_compact_test_bin = slow_bin
	g_ask_agent_bin_override[.Claude] = slow_bin
	defer {
		g_bg_compact_claude_dir = ""
		g_bg_compact_test_bin = ""
		g_ask_agent_bin_override[.Claude] = ""
	}

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer bg_test_daemon_destroy(&d)

	tidx := bg_test_make_thread(&d, "t-stale", src_sid, cwd, 170_000, 200_000)
	testing.expect(t, bg_compact_maybe_start(&d, tidx))
	bg_pid := d.bg_compacts[0].pid
	testing.expect(t, bg_pid > 0)

	// User sends immediately while background compaction is still sleeping!
	t0 := live_now_ms()
	spec := model_spec_by_id("claude-opus-5-5")
	daemon_launch_thread_turn(&d, tidx, spec, "Don't wait for compaction", cwd, nil, false)
	elapsed := live_now_ms() - t0
	testing.expect(t, elapsed < 1000, "user turn must not wait for running bg compaction")
	testing.expect_value(t, len(d.bg_compacts), 0)
	testing.expect_value(t, d.state.threads[tidx].claude_sid, src_sid) // original session untouched!
	testing.expect_value(t, len(d.state.threads[tidx].messages[len(d.state.threads[tidx].messages) - 1].steps), 0) // no false compaction step

	// Wait for the user turn and verify background child was killed & reaped cleanly (zero zombies).
	deadline := live_now_ms() + 5000
	for len(d.jobs) > 0 && live_now_ms() < deadline {
		daemon_poll_jobs(&d)
		diri_sleep_ms(10)
	}
	bg_test_reap_all(&d)
	testing.expect_value(t, len(d.reap_pids), 0)
	testing.expect_value(t, diri_pid_alive(bg_pid), i32(0))
	// After the turn finished at 85% usage, daemon_finish_job automatically started a fresh bg compaction.
	testing.expect_value(t, len(d.bg_compacts), 1)
	bg_compact_cancel(&d, "t-stale")
	bg_test_reap_all(&d)
	testing.expect_value(t, len(d.bg_compacts), 0)

	// Case B: ready fork invalidated when source transcript changes externally (digest mismatch).
	testing.expect(t, bg_test_write_file(fork_path, bg_test_fork_jsonl(src_sid, fork_sid)))
	snap := bg_compact_inspect_transcript(src_path)
	testing.expect(t, snap.valid)
	th := &d.state.threads[tidx]
	append(&d.bg_compacts, Bg_Compact_Job{
		thread_id    = strings.clone(th.id),
		status       = .Ready,
		cut          = Bg_Compact_Cut{
			source_sid        = strings.clone(src_sid),
			msg_count         = len(th.messages),
			last_msg_jid      = strings.clone(th.messages[len(th.messages) - 1].jid),
			model_id          = strings.clone("claude-opus-5-5"),
			transcript_path   = strings.clone(src_path),
			transcript_size   = snap.size,
			transcript_sha256 = snap.sha256,
			cut_uuid          = strings.clone(snap.cut_uuid),
		},
		cwd          = strings.clone(cwd),
		pid          = -1,
		stdin_fd     = -1,
		stdout_fd    = -1,
		stderr_fd    = -1,
		fork_sid     = strings.clone(fork_sid),
		saw_boundary = true,
		saw_result   = true,
		result_ok    = true,
		pre_tokens   = 170_000,
		post_tokens  = 11_000,
	})
	// External writer appends a new turn to source transcript.
	testing.expect(t, bg_test_write_file(src_path, fmt.tprintf("%s%s\n",
		bg_test_source_jsonl(src_sid),
		`{"type":"user","uuid":"u3","parentUuid":"a2","sessionId":"sess-src-300","message":{"role":"user","content":"External terminal turn"}}`,
	)))
	swapped, _, _ := bg_compact_consume_for_turn(&d, th, spec, "Next message")
	testing.expect(t, !swapped, "digest mismatch must refuse swap")
	testing.expect_value(t, th.claude_sid, src_sid)
	testing.expect_value(t, len(d.bg_compacts), 0)
	testing.expect(t, !os.exists(fork_path), "discarded unused fork file should be cleaned up")

	// Case C: explicit `/compact focus on auth` discards ready fork instead of double-compacting.
	testing.expect(t, bg_test_write_file(src_path, bg_test_source_jsonl(src_sid)))
	testing.expect(t, bg_test_write_file(fork_path, bg_test_fork_jsonl(src_sid, fork_sid)))
	snap2 := bg_compact_inspect_transcript(src_path)
	append(&d.bg_compacts, Bg_Compact_Job{
		thread_id    = strings.clone(th.id),
		status       = .Ready,
		cut          = Bg_Compact_Cut{
			source_sid        = strings.clone(src_sid),
			msg_count         = len(th.messages),
			last_msg_jid      = strings.clone(th.messages[len(th.messages) - 1].jid),
			model_id          = strings.clone("claude-opus-5-5"),
			transcript_path   = strings.clone(src_path),
			transcript_size   = snap2.size,
			transcript_sha256 = snap2.sha256,
			cut_uuid          = strings.clone(snap2.cut_uuid),
		},
		cwd          = strings.clone(cwd),
		pid          = -1,
		stdin_fd     = -1,
		stdout_fd    = -1,
		stderr_fd    = -1,
		fork_sid     = strings.clone(fork_sid),
		saw_boundary = true,
		saw_result   = true,
		result_ok    = true,
		pre_tokens   = 170_000,
		post_tokens  = 11_000,
	})
	swapped2, _, _ := bg_compact_consume_for_turn(&d, th, spec, "/compact focus on auth")
	testing.expect(t, !swapped2, "explicit /compact discards prepared fork")
	testing.expect_value(t, th.claude_sid, src_sid)
	testing.expect(t, !os.exists(fork_path), "unused fork file removed after explicit /compact")
}

// ── 5. Fork error fallback & inherited task_notification turn ────────────────

@(test)
test_bg_compact_fork_error_fallback :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	root := bg_test_dir("err")
	defer { bg_test_rm(root); delete(root) }

	claude_dir := fmt.tprintf("%s/claude", root)
	cwd := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(cwd)
	proj_dir := fmt.tprintf("%s/projects/%s", claude_dir, dup_claude_project_dir(cwd))
	_ = os.make_directory_all(proj_dir)

	src_sid := "sess-src-400"
	fork_sid := "sess-fork-401"
	src_path := fmt.tprintf("%s/%s.jsonl", proj_dir, src_sid)
	fork_path := fmt.tprintf("%s/%s.jsonl", proj_dir, fork_sid)
	testing.expect(t, bg_test_write_file(src_path, bg_test_source_jsonl(src_sid)))

	// Failing fork CLI: emits compact_result failed and exits 1.
	fail_bin := fmt.tprintf("%s/fail-claude.py", root)
	testing.expect(t, bg_test_write_file(fail_bin, fmt.tprintf(`#!/usr/bin/env python3
import json, sys
sys.stdin.readline()
print(json.dumps({{"type":"system","subtype":"status","status":"compacting","session_id":%q}}), flush=True)
print(json.dumps({{"type":"system","subtype":"status","status":None,"compact_result":"failed","session_id":%q}}), flush=True)
print(json.dumps({{"type":"result","subtype":"error","is_error":True,"session_id":%q}}), flush=True)
sys.exit(1)
`, fork_sid, fork_sid, fork_sid), exec = true))

	g_bg_compact_claude_dir = claude_dir
	g_bg_compact_test_bin = fail_bin
	defer {
		g_bg_compact_claude_dir = ""
		g_bg_compact_test_bin = ""
	}

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer bg_test_daemon_destroy(&d)

	tidx := bg_test_make_thread(&d, "t-err", src_sid, cwd, 165_000, 200_000)
	testing.expect(t, bg_compact_maybe_start(&d, tidx))

	deadline := live_now_ms() + 5000
	for len(d.bg_compacts) > 0 && live_now_ms() < deadline {
		bg_compact_tick(&d)
		diri_sleep_ms(10)
	}
	testing.expect_value(t, len(d.bg_compacts), 0)
	testing.expect_value(t, d.state.threads[tidx].claude_sid, src_sid)
	testing.expect_value(t, d.state.threads[tidx].last_error, "") // silent fallback: no noisy error
	// Attempt recorded: does NOT spin in a retry loop for the exact same cut-point.
	testing.expect(t, !bg_compact_maybe_start(&d, tidx), "must not retry failed cut-point")

	// Inherited task_notification turn before /compact completes cleanly.
	notif_bin := fmt.tprintf("%s/notif-claude.py", root)
	testing.expect(t, bg_test_write_file(notif_bin, fmt.tprintf(`#!/usr/bin/env python3
import json, sys
sys.stdin.readline()
with open(%q, "w") as f:
    f.write(%q)
print(json.dumps({{"type":"system","subtype":"task_notification","session_id":%q}}), flush=True)
print(json.dumps({{"type":"result","subtype":"success","is_error":False,"session_id":%q,"result":""}}), flush=True)
print(json.dumps({{"type":"system","subtype":"compact_boundary","session_id":%q,"compact_metadata":{{"trigger":"manual","pre_tokens":165000,"post_tokens":13000}}}}), flush=True)
print(json.dumps({{"type":"result","subtype":"success","is_error":False,"session_id":%q,"result":""}}), flush=True)
sys.stdin.read()
`, fork_path, bg_test_fork_jsonl(src_sid, fork_sid), fork_sid, fork_sid, fork_sid, fork_sid), exec = true))

	g_bg_compact_test_bin = notif_bin
	tidx2 := bg_test_make_thread(&d, "t-notif", src_sid, cwd, 165_000, 200_000)
	testing.expect(t, bg_compact_maybe_start(&d, tidx2))
	deadline = live_now_ms() + 5000
	for live_now_ms() < deadline {
		bg_compact_tick(&d)
		if len(d.bg_compacts) == 1 && d.bg_compacts[0].status == .Ready do break
		diri_sleep_ms(10)
	}
	testing.expect(t, len(d.bg_compacts) == 1 && d.bg_compacts[0].status == .Ready, "waits through task_notification turn to /compact result")
}

// ── 6. Cleanup (archive/delete/stop/shutdown), handoff survival, zero leaks ──

@(test)
test_bg_compact_cleanup_handoff_and_zero_leaks :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	root := bg_test_dir("clean")
	defer { bg_test_rm(root); delete(root) }

	claude_dir := fmt.tprintf("%s/claude", root)
	cwd := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(cwd)
	proj_dir := fmt.tprintf("%s/projects/%s", claude_dir, dup_claude_project_dir(cwd))
	_ = os.make_directory_all(proj_dir)

	src_sid := "sess-src-500"
	src_path := fmt.tprintf("%s/%s.jsonl", proj_dir, src_sid)
	testing.expect(t, bg_test_write_file(src_path, bg_test_source_jsonl(src_sid)))

	sleep_bin := fmt.tprintf("%s/sleep-claude.py", root)
	testing.expect(t, bg_test_write_file(sleep_bin, `#!/usr/bin/env python3
import sys, time
sys.stdin.readline()
time.sleep(30)
`, exec = true))

	g_bg_compact_claude_dir = claude_dir
	g_bg_compact_test_bin = sleep_bin
	defer {
		g_bg_compact_claude_dir = ""
		g_bg_compact_test_bin = ""
	}

	// Verify zero heap leaks across spawn -> archive/delete -> handoff -> drop using Tracking_Allocator.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	orig_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig_alloc

	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer bg_test_daemon_destroy(&d)

		// Thread close kills running compaction cleanly.
		ti1 := bg_test_make_thread(&d, "t-del", src_sid, cwd, 165_000, 200_000)
		testing.expect(t, bg_compact_maybe_start(&d, ti1))
		p1 := d.bg_compacts[0].pid
		testing.expect(t, journal_daemon_close_thread(&d, "t-del"))
		testing.expect_value(t, len(d.bg_compacts), 0)
		bg_test_reap_all(&d)
		testing.expect_value(t, diri_pid_alive(p1), i32(0))

		// Thread archive kills running compaction cleanly.
		ti2 := bg_test_make_thread(&d, "t-arch", src_sid, cwd, 165_000, 200_000)
		testing.expect(t, bg_compact_maybe_start(&d, ti2))
		p2 := d.bg_compacts[0].pid
		daemon_handle_client_line(&d, -1, `{"op":"set_thread_flags","thread_id":"t-arch","archived":true}`)
		testing.expect_value(t, len(d.bg_compacts), 0)
		bg_test_reap_all(&d)
		testing.expect_value(t, diri_pid_alive(p2), i32(0))

		// Daemon handoff preserves Ready background compactions cleanly.
		ti3 := bg_test_make_thread(&d, "t-ho", src_sid, cwd, 165_000, 200_000)
		snap := bg_compact_inspect_transcript(src_path)
		append(&d.bg_compacts, Bg_Compact_Job{
			thread_id    = strings.clone("t-ho"),
			status       = .Ready,
			cut          = Bg_Compact_Cut{
				source_sid        = strings.clone(src_sid),
				msg_count         = len(d.state.threads[ti3].messages),
				last_msg_jid      = strings.clone(d.state.threads[ti3].messages[1].jid),
				model_id          = strings.clone("claude-opus-5-5"),
				transcript_path   = strings.clone(src_path),
				transcript_size   = snap.size,
				transcript_sha256 = snap.sha256,
				cut_uuid          = strings.clone(snap.cut_uuid),
			},
			cwd          = strings.clone(cwd),
			pid          = -1,
			stdin_fd     = -1,
			stdout_fd    = -1,
			stderr_fd    = -1,
			fork_sid     = strings.clone("sess-ho-fork"),
			saw_boundary = true,
			saw_result   = true,
			result_ok    = true,
			pre_tokens   = 165_000,
			post_tokens  = 12_000,
		})

		sb := strings.builder_make(context.temp_allocator)
		daemon_handoff_write_json(&d, &sb)
		ho_json := strings.to_string(sb)

		d2: Daemon
		d2.listen_fd = -1
		store_state_init(&d2.state)
		defer bg_test_daemon_destroy(&d2)
		_ = bg_test_make_thread(&d2, "t-ho", src_sid, cwd, 165_000, 200_000)
		_ = daemon_handoff_adopt(&d2, transmute([]u8)ho_json)

		testing.expect_value(t, len(d2.bg_compacts), 1)
		if len(d2.bg_compacts) == 1 {
			testing.expect_value(t, d2.bg_compacts[0].status, Bg_Compact_Status.Ready)
			testing.expect_value(t, d2.bg_compacts[0].fork_sid, "sess-ho-fork")
			testing.expect_value(t, d2.bg_compacts[0].cut.transcript_sha256, snap.sha256)
			testing.expect_value(t, d2.bg_compacts[0].pre_tokens, i64(165_000))
			testing.expect_value(t, d2.bg_compacts[0].post_tokens, i64(12_000))
		}

		// Daemon rest stays busy while a compaction is Running, not when only Ready.
		testing.expect(t, !daemon_rest_busy(&d2), "Ready compaction alone must not block daemon rest")
		ti4 := bg_test_make_thread(&d, "t-rest", src_sid, cwd, 165_000, 200_000)
		testing.expect(t, bg_compact_maybe_start(&d, ti4))
		testing.expect(t, daemon_rest_busy(&d), "Running compaction keeps daemon alive until finished")
		bg_compact_cancel(&d, "t-rest")
		bg_test_reap_all(&d)
	}
	free_all(context.temp_allocator)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ── 7. Headless Metal visual capture (dark + light) ──────────────────────────
// Run with:
//   DIRI_BG_COMPACT_PNG=/tmp/bg-compact-shots odin test src -define:ODIN_TEST_NAMES=diri.test_bg_compact_visual_png ...

@(test)
test_bg_compact_visual_png :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	png_dir, has_png := os.lookup_env("DIRI_BG_COMPACT_PNG", context.allocator)
	if !has_png || len(png_dir) == 0 {
		if has_png do delete(png_dir)
		return
	}
	defer delete(png_dir)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	_ = os.make_directory_all(png_dir)

	saved := test_home_save()
	defer test_home_restore(saved)
	home := bg_test_dir("vis")
	defer { bg_test_rm(home); delete(home) }
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.set_env("HOME", home)

	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")

	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}

	w: f32 = 1280
	h: f32 = 820
	render_frame :: proc(w, h: f32) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, w, h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
	save_png :: proc(dir, name: string, w, h: f32) -> bool {
		for _ in 0 ..< 45 do render_frame(w, h)
		bg := g_sc.bg
		bg[3] = 1
		path := fmt.tprintf("%s/%s", dir, name)
		return diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_sc.qc, w, h, &bg[0])
	}

	// Populate active thread "s-a" at 82% context usage (idle after turn — quiet UI, zero slop).
	ti := store_find_thread(&g_app.client.state, "s-a")
	th := &g_app.client.state.threads[ti]
	delete(th.title)
	th.title = strings.clone("Stream parser audit")
	for &m in th.messages do store_message_destroy(&m)
	clear(&th.messages)
	th.ctx_used_tokens = 164_200
	th.ctx_window_tokens = 200_000
	append(&th.messages,
		Store_Message{
			from_user  = true,
			model_id   = strings.clone("claude-opus-5-5"),
			text       = strings.clone("Audit the streaming parser and check every error boundary."),
			started_at = diri_now_unix() - 420,
		},
		Store_Message{
			from_user   = false,
			model_id    = strings.clone("claude-opus-5-5"),
			text        = strings.clone("Audited all four parser paths. Found two partial-line truncation cases on EOF and fixed both with unit tests."),
			started_at  = diri_now_unix() - 400,
			worked_secs = 28,
		},
	)
	g_app.client.dirty_version += 1
	sync_app_from_daemon(&g_app)
	g_app.dark_mode = true
	testing.expect(t, save_png(png_dir, "bg-compact-before-dark.png", w, h), "before dark png")

	// Next turn starts after prepared background compaction finishes:
	// seamless swap to compacted fork -> clean compaction step + immediate context meter drop (82% -> 6%).
	th = &g_app.client.state.threads[store_find_thread(&g_app.client.state, "s-a")]
	th.ctx_used_tokens = 12_400
	th.ctx_window_tokens = 200_000
	append(&th.messages, Store_Message{
		from_user  = true,
		model_id   = strings.clone("claude-opus-5-5"),
		text       = strings.clone("Now add benchmarks for 10 MB transcripts and verify memory stays flat."),
		started_at = diri_now_unix() - 18,
	})
	reply := Store_Message{
		from_user          = false,
		model_id           = strings.clone("claude-opus-5-5"),
		text               = strings.clone("Added the 10 MB streaming transcript benchmark. Peak heap stays at 48 KB per line and full SHA-256 verification completes in 14 ms."),
		started_at         = diri_now_unix() - 16,
		worked_secs        = 11,
		steps_user_toggled = true,
		steps_expanded     = true,
	}
	_ = msg_step_append(&reply, compaction_done_label(164_200, 12_400), Step_Meta{kind = .Other, status = .Done})
	_ = msg_step_append(&reply, "Edit diri-odin/src/bg_compaction_tests.odin", Step_Meta{kind = .Edit, status = .Done, add = 64, del = 0})
	_ = msg_step_append(&reply, "Run odin test src", Step_Meta{kind = .Command, status = .Done})
	append(&th.messages, reply)
	g_app.client.dirty_version += 1
	sync_app_from_daemon(&g_app)

	g_app.dark_mode = true
	testing.expect(t, save_png(png_dir, "bg-compact-after-dark.png", w, h), "after dark png")

	g_app.dark_mode = false
	testing.expect(t, save_png(png_dir, "bg-compact-after-light.png", w, h), "after light png")
}
