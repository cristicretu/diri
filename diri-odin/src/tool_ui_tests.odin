package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(test)
test_step_meta_additive_tokens :: proc(t: ^testing.T) {
	buf: [32]u8
	// Backwards-compatible legacy tokens remain byte-identical.
	testing.expect_value(t, step_meta_token({kind = .Command}, buf[:]), "c")
	testing.expect_value(t, step_meta_token({kind = .Edit, add = 12, del = 3}, buf[:]), "e+12-3")
	testing.expect_value(t, step_meta_token({kind = .Thinking}, buf[:]), "t")

	// New additive status + exit code tokens roundtrip cleanly.
	m1 := Step_Meta{kind = .Command, status = .Failed, exit_code = 1, has_exit = true}
	tok1 := step_meta_token(m1, buf[:])
	testing.expect_value(t, tok1, "c:f:1")
	p1 := step_meta_parse(tok1)
	testing.expect_value(t, p1.kind, Step_Kind.Command)
	testing.expect_value(t, p1.status, Step_Status.Failed)
	testing.expect_value(t, p1.exit_code, i32(1))
	testing.expect(t, p1.has_exit, "has_exit roundtrips")

	m2 := Step_Meta{kind = .Edit, add = 5, del = 2, status = .Done}
	tok2 := step_meta_token(m2, buf[:])
	testing.expect_value(t, tok2, "e+5-2:d")
	p2 := step_meta_parse(tok2)
	testing.expect_value(t, p2.kind, Step_Kind.Edit)
	testing.expect_value(t, p2.add, i32(5))
	testing.expect_value(t, p2.del, i32(2))
	testing.expect_value(t, p2.status, Step_Status.Done)

	// Legacy tokens still parse identically.
	legacy := step_meta_parse("e+9-4")
	testing.expect_value(t, legacy.kind, Step_Kind.Edit)
	testing.expect_value(t, legacy.add, i32(9))
	testing.expect_value(t, legacy.del, i32(4))
	testing.expect_value(t, legacy.status, Step_Status.Unknown)
}

@(test)
test_tool_output_clean_and_diff_builder :: proc(t: ^testing.T) {
	raw := "\x1b[31mExit code 2\x1b[0m\n\ncompiling...\rcompiling 100%\n\x1b[32mFAIL\x1b[0m test_foo\n"
	cleaned, trunc, ec, has_ec := tool_output_clean(raw, context.temp_allocator)
	testing.expect(t, !trunc, "small output not truncated")
	testing.expect(t, has_ec, "exit code parsed from leading line")
	testing.expect_value(t, ec, i32(2))
	testing.expect_value(t, cleaned, "compiling 100%\nFAIL test_foo")

	// Inline diff from old_text / new_text keeps up to 2 context lines around change.
	old_s := "a\nb\nc\nd\ne\nf"
	new_s := "a\nb\nc\nD2\nD3\ne\nf"
	dl := tool_build_diff_lines(old_s, new_s, "", context.temp_allocator)
	adds, dels, ctx := 0, 0, 0
	for l in dl {
		#partial switch l.kind {
		case .Add:     adds += 1
		case .Del:     dels += 1
		case .Context: ctx += 1
		}
	}
	testing.expect_value(t, adds, 2)
	testing.expect_value(t, dels, 1)
	testing.expect_value(t, ctx, 4) // 2 before + 2 after

	// Unified diff_text parsing.
	ud := "--- a/foo.odin\n+++ b/foo.odin\n@@ -10,2 +10,3 @@\n line10\n-old11\n+new11\n+new12\n"
	ul := tool_build_diff_lines("", "", ud, context.temp_allocator)
	testing.expect(t, len(ul) >= 5, "unified diff parsed")
	testing.expect_value(t, ul[0].kind, Tool_Diff_Line_Kind.Hunk)
	testing.expect_value(t, ul[2].kind, Tool_Diff_Line_Kind.Del)
	testing.expect_value(t, ul[2].old_no, i32(11))
	testing.expect_value(t, ul[3].kind, Tool_Diff_Line_Kind.Add)
	testing.expect_value(t, ul[3].new_no, i32(11))
}

@(private = "file")
g_tool_dir_test_mu: sync.Mutex // g_tool_details_dir_override is app-wide

@(test)
test_tool_detail_sidecar_and_wire_roundtrip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_tool_dir_test_mu)
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	td_base, _ := os.temp_dir(context.temp_allocator)
	tmp_dir := fmt.tprintf("%s/diri-td-test-%d", strings.trim_right(td_base, "/"), diri_now_unix())
	_ = os.make_directory(tmp_dir)
	tid := "thread-td-rt"
	defer {
		g_tool_details_dir_override = ""
		tool_details_clear_thread(tid)
		tool_details_clear_thread("thread-wire")
	}
	g_tool_details_dir_override = tmp_dir
	tool_details_clear_thread(tid)

	tool_detail_upsert(tid, Tool_Detail{
		msg_idx   = 1,
		step_idx  = 0,
		tool_id   = "tu-bash-1",
		tool_name = "Bash",
		kind      = .Command,
		status    = .Failed,
		command   = "odin test src",
		output    = "FAIL: expected 3 got 2",
		exit_code = 1,
		has_exit  = true,
	}, true)

	// Clear memory and verify lazy disk reload.
	tool_details_clear_thread(tid)
	got, ok := tool_detail_get(tid, 1, 0)
	testing.expect(t, ok, "reloaded from sidecar json")
	testing.expect_value(t, got.command, "odin test src")
	testing.expect_value(t, got.output, "FAIL: expected 3 got 2")
	testing.expect_value(t, got.exit_code, i32(1))
	testing.expect_value(t, got.status, Step_Status.Failed)

	// Wire ingest.
	wire := `{"ev":"tool_detail","thread_id":"thread-wire","d":{"mi":0,"si":2,"k":5,"st":2,"fp":"src/main.odin","old":"a","new":"b","add":1,"del":1}}`
	val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	testing.expect(t, tool_detail_ingest_wire(val.(json.Object)), "wire ingested")
	wd, wok := tool_detail_get("thread-wire", 0, 2)
	testing.expect(t, wok, "wire detail retrievable")
	testing.expect_value(t, wd.file_path, "src/main.odin")
	testing.expect_value(t, wd.add, i32(1))
}

@(test)
test_claude_stream_rich_tool_use_result_and_thinking :: proc(t: ^testing.T) {
	line_use := `{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Check the diff tokenizer before editing."},{"type":"tool_use","id":"tu-edit-1","name":"Edit","input":{"file_path":"/repo/src/work_log.odin","old_string":"a\nb","new_string":"a\nc\nd"}},{"type":"tool_use","id":"tu-bash-1","name":"Bash","input":{"command":"odin test src -define:FOO=1","description":"Run Odin tests"}}]}}`
	ev, ok := parse_provider_stream_line(.Claude, line_use)
	testing.expect(t, ok, "assistant line parsed")
	testing.expect_value(t, ev.thinking_text, "Check the diff tokenizer before editing.")
	testing.expect_value(t, ev.tool_use_count, 2)
	testing.expect(t, ev.tool_uses[0].has_detail, "edit has detail")
	testing.expect_value(t, ev.tool_uses[0].detail.file_path, "/repo/src/work_log.odin")
	testing.expect_value(t, ev.tool_uses[0].detail.old_text, "a\nb")
	testing.expect_value(t, ev.tool_uses[0].detail.new_text, "a\nc\nd")
	testing.expect(t, ev.tool_uses[1].has_detail, "bash has detail")
	testing.expect_value(t, ev.tool_uses[1].detail.command, "odin test src -define:FOO=1")

	line_res := `{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu-bash-1","is_error":true,"content":"Exit code 1\nassertion failed"}]}}`
	evr, okr := parse_provider_stream_line(.Claude, line_res)
	testing.expect(t, okr, "tool_result parsed")
	testing.expect_value(t, evr.tool_result_count, 1)
	testing.expect_value(t, evr.tool_results[0].tool_id, "tu-bash-1")
	testing.expect(t, evr.tool_results[0].is_error, "is_error preserved")
	testing.expect_value(t, evr.tool_results[0].exit_code, i32(1))
	testing.expect_value(t, evr.tool_results[0].output, "assertion failed")
}

@(test)
test_work_log_failed_steps_stay_unfolded_and_drawer_adds_height :: proc(t: ^testing.T) {
	steps := [4]string{"Read src/a.odin", "Read src/b.odin", "Run tests", "Read src/c.odin"}
	metas := [4]Step_Meta{
		{kind = .Read, status = .Done},
		{kind = .Read, status = .Done},
		{kind = .Command, status = .Failed, exit_code = 1, has_exit = true},
		{kind = .Read, status = .Done},
	}
	items := make([dynamic]Wl_Item, context.temp_allocator)
	work_log_build(steps[:], metas[:], &items)
	// First 2 healthy reads fold into a Group; failed command stays its own Action; final read stays Action.
	testing.expect_value(t, len(items), 3)
	testing.expect_value(t, items[0].kind, Wl_Item_Kind.Group)
	testing.expect_value(t, items[1].kind, Wl_Item_Kind.Action)
	testing.expect_value(t, items[1].first, 2)
	testing.expect_value(t, items[2].kind, Wl_Item_Kind.Action)

	// Adding a Tool_Detail and opening step 2 increases measured work log height.
	defer tool_details_clear_thread("t-wl-h")
	tool_detail_upsert("t-wl-h", Tool_Detail{
		msg_idx = 0, step_idx = 2, kind = .Command, status = .Failed,
		command = "odin test src", output = "FAIL line 42\nexpected 1 got 0", exit_code = 1, has_exit = true,
	}, false)
	h_closed, _, _ := measure_work_log(steps[:], metas[:], 640, {expanded = true, thread_id = "t-wl-h", msg_idx = 0}, .Default, nil)
	open_s := [1]int{2}
	h_open, _, _ := measure_work_log(steps[:], metas[:], 640, {expanded = true, thread_id = "t-wl-h", msg_idx = 0, open_steps = open_s[:]}, .Default, nil)
	testing.expect(t, h_open > h_closed + 50.0, "expanded tool drawer adds height")
}

@(test)
test_agent_events_ui_todos_and_plan_card :: proc(t: ^testing.T) {
	tid := "t-ae-ui-1"
	todos := make([dynamic]Agent_Todo, 0, 3, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Parse tool results", status = .Completed})
	append(&todos, Agent_Todo{text = "Draw inline diff", active_form = "Drawing inline diff", status = .In_Progress})
	append(&todos, Agent_Todo{text = "Ship visual PR", status = .Pending})
	evs := [2]Agent_Event{
		{kind = .Todos, todos = todos},
		{kind = .Plan, plan = "# Structured Tools Plan\n\n1. Persist sidecar details.\n2. Render inline drawers.\n"},
	}
	agent_events_apply(tid, evs[:])
	th := Store_Thread{id = tid, running = true}
	ev, ok := todo_dock_visible(&th)
	testing.expect(t, ok, "todo dock visible while running")
	done, in_prog, total, act := todo_dock_counts(ev.todos[:])
	testing.expect_value(t, done, 1)
	testing.expect_value(t, in_prog, 1)
	testing.expect_value(t, total, 3)
	testing.expect_value(t, act, "Drawing inline diff")
	testing.expect(t, todo_dock_pad(&th) > 30.0, "todo dock reserves pad")

	pev, pok := plan_card_visible(&th)
	testing.expect(t, pok, "plan card visible")
	testing.expect_value(t, plan_card_title(pev.plan), "Structured Tools Plan")
	testing.expect_value(t, plan_card_title("Plain body without heading"), "Plan")
}

@(test)
test_mermaid_and_details_parsing :: proc(t: ^testing.T) {
	flow_lines := []string{
		"flowchart LR",
		"  A[Agent Stream] --> B{Tool Kind}",
		"  B -->|Bash| C(Output Well)",
		"  B -.->|Edit| D[Inline Diff]",
		"  D --> A", // cycle must terminate safely
	}
	fd := mermaid_parse(flow_lines)
	testing.expect_value(t, fd.kind, Mermaid_Kind.Flowchart)
	testing.expect_value(t, fd.dir, Mermaid_Dir.LR)
	testing.expect_value(t, len(fd.nodes), 4)
	testing.expect_value(t, len(fd.edges), 4)
	testing.expect_value(t, fd.nodes[1].shape, Mermaid_Shape.Diamond)
	testing.expect_value(t, fd.edges[1].label, "Bash")
	testing.expect_value(t, fd.edges[2].style, Mermaid_Edge_Style.Dashed)

	seq_lines := []string{
		"sequenceDiagram",
		"  participant D as Daemon",
		"  participant G as GUI",
		"  D->>G: tool_detail event",
		"  Note over D,G: Sidecar cached",
		"  G-->>D: expand drawer",
	}
	sd := mermaid_parse(seq_lines)
	testing.expect_value(t, sd.kind, Mermaid_Kind.Sequence)
	testing.expect_value(t, len(sd.seq_p), 2)
	testing.expect_value(t, sd.seq_p[0].label, "Daemon")
	testing.expect_value(t, len(sd.seq_m), 3)
	testing.expect_value(t, sd.seq_m[1].kind, Mermaid_Seq_Msg_Kind.Note)
	testing.expect(t, sd.seq_m[2].dashed, "return arrow is dashed")

	state_lines := []string{
		"stateDiagram-v2",
		"  [*] --> Running",
		"  Running --> Done : exit 0",
		"  Done --> [*]",
	}
	std := mermaid_parse(state_lines)
	testing.expect_value(t, std.kind, Mermaid_Kind.State)
	testing.expect_value(t, len(std.nodes), 4)
	testing.expect_value(t, std.nodes[0].shape, Mermaid_Shape.Start_End)

	// Markdown parser integrates ```mermaid and <details>.
	md := "Summary:\n\n```mermaid\nflowchart TD\n  A[Start] --> B[End]\n```\n\n<details>\n<summary>Full benchmark trace</summary>\nMedian latency: **12 ms**\n</details>\n"
	doc := words_parse(md, false)
	has_mm, has_det := false, false
	for blk in doc.blocks {
		if blk.kind == .Mermaid do has_mm = true
		if blk.kind == .Details {
			has_det = true
			testing.expect_value(t, blk.lang, "Full benchmark trace")
			testing.expect(t, strings.contains(blk.url, "12 ms"), "details body captured")
		}
	}
	testing.expect(t, has_mm, "mermaid fence parsed as .Mermaid block")
	testing.expect(t, has_det, "details tag parsed as .Details block")
}

@(test)
test_tool_image_base64_extract_and_sidecar_roundtrip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_tool_dir_test_mu)
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	td_base, _ := os.temp_dir(context.temp_allocator)
	tmp_dir := fmt.tprintf("%s/diri-img-test-%d", strings.trim_right(td_base, "/"), diri_now_unix())
	_ = os.make_directory(tmp_dir)
	tid := "thread-img-rt"
	defer {
		g_tool_details_dir_override = ""
		tool_details_clear_thread(tid)
		os.remove_all(tmp_dir)
	}
	g_tool_details_dir_override = tmp_dir

	// Valid 1x1 PNG encoded in base64 (67 bytes decoded).
	png_b64 :: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
	line := fmt.tprintf(`{{"type":"user","message":{{"content":[{{"type":"tool_result","tool_use_id":"tu-shot-1","content":[{{"type":"text","text":"Captured viewport"}},{{"type":"image","source":{{"type":"base64","media_type":"image/png","data":"%s"}}}}]}}]}}}}`, png_b64)
	ev, ok := parse_provider_stream_line(.Claude, line)
	testing.expect(t, ok, "image tool_result parsed")
	testing.expect_value(t, ev.tool_result_count, 1)
	testing.expect_value(t, ev.tool_results[0].output, "Captured viewport")
	testing.expect_value(t, len(ev.tool_results[0].images), 1)
	if len(ev.tool_results[0].images) == 1 {
		img_path := ev.tool_results[0].images[0]
		testing.expect(t, strings.has_suffix(img_path, ".png"), img_path)
		testing.expect(t, os.exists(img_path), "decoded image written to disk")

		// Sidecar persistence roundtrips `imgs`.
		imgs := make([dynamic]string, 0, 1, context.temp_allocator)
		append(&imgs, img_path)
		tool_detail_upsert(tid, Tool_Detail{
			msg_idx   = 0,
			step_idx  = 0,
			tool_id   = "tu-shot-1",
			tool_name = "mcp__browser__screenshot",
			kind      = .Other,
			status    = .Done,
			output    = "Captured viewport",
			images    = imgs,
		}, true)
		tool_details_clear_thread(tid)
		got, gok := tool_detail_get(tid, 0, 0)
		testing.expect(t, gok, "reloaded image detail from sidecar")
		testing.expect_value(t, len(got.images), 1)
		if len(got.images) == 1 {
			testing.expect_value(t, got.images[0], img_path)
		}
	}
}

@(test)
test_interleaved_narration_preserves_full_markdown :: proc(t: ^testing.T) {
	tid := "t-nar-md"
	defer tool_details_clear_thread(tid)
	d: Daemon
	d.listen_fd = -1
	th := Store_Thread{id = strings.clone(tid)}
	defer store_thread_destroy(&th)
	job := Daemon_Job{thread_id = tid, msg_idx = 1}
	m: Store_Message
	defer store_message_destroy(&m)
	md := "Found two root causes in `src/work_log.odin`:\n\n- Running steps were clipped out of the work log list.\n- Mid-turn markdown was flattened into a single line.\n\nUpdating both now."
	m.text = strings.clone(md)
	daemon_demote_text_into_steps(&d, &th, &job, &m)
	testing.expect_value(t, m.text, "")
	testing.expect_value(t, len(m.steps), 1)
	testing.expect_value(t, m.step_meta[0].kind, Step_Kind.Narration)

	det, ok := tool_detail_get(tid, 1, 0)
	testing.expect(t, ok, "full narration stored in Tool_Detail")
	testing.expect_value(t, det.kind, Step_Kind.Narration)
	testing.expect_value(t, det.output, md)

	h_rich, _, _ := measure_work_log(m.steps[:], m.step_meta[:], 600, {expanded = true, thread_id = tid, msg_idx = 1}, .Default, nil)
	h_plain, _, _ := measure_work_log(m.steps[:], m.step_meta[:], 600, {expanded = true}, .Default, nil)
	testing.expect(t, h_rich > h_plain + 30.0, "rich interleaved markdown measures taller than flattened one-liner")
}

@(test)
test_live_running_step_stays_visible_and_drawer_scrolls :: proc(t: ^testing.T) {
	tid := "t-live-scroll"
	defer tool_details_clear_thread(tid)

	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 30 {
		fmt.sbprintf(&sb, "[%02d/30] Running test_case_%d ... ok\n", i, i)
	}
	tool_detail_upsert(tid, Tool_Detail{
		msg_idx   = 0,
		step_idx  = 1,
		tool_id   = "tu-run-live",
		tool_name = "Bash",
		kind      = .Command,
		status    = .Running,
		command   = "odin test src",
		output    = strings.to_string(sb),
	}, false)

	steps := [2]string{"Read src/work_log.odin", "Run odin test src"}
	metas := [2]Step_Meta{{kind = .Read, status = .Done}, {kind = .Command, status = .Running}}
	a := Work_Log_Args{running = true, expanded = true, thread_id = tid, msg_idx = 0}
	vis := work_log_list_steps_for(steps[:], metas[:], a)
	testing.expect_value(t, len(vis), 2)

	// Running step must not be folded into a group with prior completed reads.
	items := make([dynamic]Wl_Item, context.temp_allocator)
	work_log_build(vis, metas[:], &items)
	testing.expect_value(t, len(items), 2)
	testing.expect_value(t, items[1].kind, Wl_Item_Kind.Action)

	// Scroll slot clamps and releases stick_bottom when scrolling up, re-latches at bottom.
	k: u64 = 0x5151_5151_5151_0001
	slot := &g_tool_scrolls[k % TOOL_SCROLL_SLOTS]
	slot^ = Tool_Drawer_Scroll{key = k, offset = 240, stick_bottom = true, seen_lines = 30}
	g_tool_scroll_hits[0] = Tool_Drawer_Scroll_Hit{key = k, r = Rect{10, 10, 400, 160}, max_scroll = 240}
	g_tool_scroll_hit_count = 1
	defer g_tool_scroll_hit_count = 0

	testing.expect(t, tool_drawer_wheel(100, 80, 32.0), "wheel up consumed by drawer")
	testing.expect(t, slot.offset < 240, "scrolled up")
	testing.expect(t, !slot.stick_bottom, "auto-follow paused on manual scroll up")

	testing.expect(t, tool_drawer_wheel(100, 80, -300.0), "wheel down consumed by drawer")
	testing.expect_value(t, slot.offset, f32(240))
	testing.expect(t, slot.stick_bottom, "auto-follow resumed at bottom")
}

// The service lets go of a chat's tool output, and gets all of it back. What isn't on disk stays.
@(test)
test_tool_details_rest_loses_nothing :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_tool_dir_test_mu)
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	td_base, _ := os.temp_dir(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-td-rest-%d", strings.trim_right(td_base, "/"), diri_now_unix())
	_ = os.make_directory(dir)
	g_tool_details_dir_override = dir
	tid := "t-rest"
	defer {
		_ = os.chmod(dir, os.perm(0o755))
		g_tool_details_dir_override = ""
		tool_details_clear_thread(tid)
		os.remove_all(dir)
	}
	step :: proc(i: int, out: string) -> Tool_Detail { return {msg_idx = 1, step_idx = i, kind = .Command, status = .Done, output = out} }
	held :: proc() -> bool { return "t-rest" in g_tool_details }

	tool_detail_upsert(tid, step(0, "first")) // not saved yet
	tool_details_rest()
	testing.expect(t, held(), "just used: kept")
	tool_details_rest(rest = 0)
	testing.expect(t, !held(), "a quiet chat's output is let go")
	got, _ := tool_detail_get(tid, 1, 0)
	testing.expect_value(t, got.output, "first")
	tool_details_rest(tid)
	testing.expect(t, !held(), "a closed chat's output is let go")

	when ODIN_OS != .Windows {
		// The folder can't be written: the only copy stays in memory.
		tool_detail_upsert(tid, step(1, "second"))
		_ = os.chmod(dir, os.perm(0o555))
		tool_details_rest(tid)
		testing.expect(t, held(), "not saved: kept")
		_ = os.chmod(dir, os.perm(0o755))
		tool_details_rest(tid)
		testing.expect(t, !held())

		// The file can't be read for a moment: it isn't replaced by what came since.
		file := fmt.tprintf("%s/t-rest.json", dir)
		_ = os.chmod(file, os.perm(0o000))
		tool_detail_upsert(tid, step(2, "third"), true)
		_ = os.chmod(file, os.perm(0o644))
		tool_details_rest(tid)
	} else {
		tool_detail_upsert(tid, step(1, "second"))
		tool_detail_upsert(tid, step(2, "third"), true)
	}
	for want, i in ([]string{"first", "second", "third"}) {
		d, _ := tool_detail_get(tid, 1, i)
		testing.expect_value(t, d.output, want)
	}

	// Broken characters don't cost the chat the rest of its output, and a damaged file is set aside.
	tool_detail_upsert(tid, step(3, "ok \xe2\x86 end"), true)
	tool_details_rest(tid)
	for want, i in ([]string{"first", "second", "third", "ok \uFFFD end"}) {
		d, _ := tool_detail_get(tid, 1, i)
		testing.expect_value(t, d.output, want)
	}
	tool_details_rest(tid)
	_ = os.write_entire_file(fmt.tprintf("%s/t-rest.json", dir), transmute([]u8)string("{\"items\":[{"))
	tool_detail_upsert(tid, step(4, "later"), true)
	testing.expect(t, os.exists(fmt.tprintf("%s/t-rest.json.bad", dir)))
	clean, _, _, _ := tool_output_clean("a \x1b→ b")
	testing.expect_value(t, clean, "a  b")
}
