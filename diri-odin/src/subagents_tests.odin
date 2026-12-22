package diri

import "core:strings"
import "core:testing"

// Real `claude -p --output-format stream-json --verbose --include-partial-messages` output
// (trimmed of usage blobs, paths rewritten to /w): two parallel subagents, one background
// subagent, and an Agent call that fails.
FIXTURE_SUB_PARALLEL :: #load("testdata/claude_subagents_parallel.jsonl", string)
FIXTURE_SUB_BACKGROUND :: #load("testdata/claude_subagent_background.jsonl", string)
FIXTURE_SUB_FAILED :: #load("testdata/claude_subagent_failed.jsonl", string)
FIXTURE_SUB_TEXT :: #load("testdata/claude_subagent_text.jsonl", string) // with --forward-subagent-text

Sub_Test_Run :: struct {
	steps: [dynamic]string,
	text:  [dynamic]u8,
	refs:  [dynamic]Sub_Test_Ref,
}
Sub_Test_Ref :: struct {
	id:  string,
	idx: int,
}

// Mirrors daemon_process_job_line's step handling (record/upgrade by tool id, results,
// main-thread text) without a daemon.
sub_test_feed :: proc(run: ^Sub_Test_Run, fixture: string, now: i64) {
	rest := fixture
	for line in strings.split_lines_iterator(&rest) {
		ev, ok := parse_provider_stream_line(.Claude, line, context.temp_allocator)
		if !ok do continue
		for ti in 0 ..< ev.tool_use_count {
			tu := ev.tool_uses[ti]
			upgraded := false
			if len(tu.id) > 0 {
				for r in run.refs do if r.id == tu.id {
					run.steps[r.idx] = strings.clone(subagent_keep_stamp(tu.label, run.steps[r.idx], now + 5), context.temp_allocator)
					upgraded = true
				}
			}
			if upgraded do continue
			lbl := strings.clone(subagent_keep_stamp(tu.label, "", now), context.temp_allocator)
			if len(tu.id) > 0 do append(&run.refs, Sub_Test_Ref{strings.clone(tu.id, context.temp_allocator), len(run.steps)})
			append(&run.steps, lbl)
		}
		if len(ev.subagent_result) > 0 {
			if ri, has := subagent_result_slot(run.steps[:], ev.subagent_result); has {
				rec := strings.clone(ev.subagent_result, context.temp_allocator)
				if ri >= 0 do run.steps[ri] = rec
				else do append(&run.steps, rec)
			}
		}
		if !ev.subagent_only && len(ev.fallback_full_text) > 0 && !ev.has_tool_use {
			clear(&run.text)
			append(&run.text, ..transmute([]u8)ev.fallback_full_text)
		}
	}
}

@(test)
test_subagents_parallel_fixture :: proc(t: ^testing.T) {
	run: Sub_Test_Run
	defer {delete(run.steps); delete(run.text); delete(run.refs)}
	sub_test_feed(&run, FIXTURE_SUB_PARALLEL, 1000)

	sm: Subagent_Msg
	defer subagent_msg_destroy(&sm)
	subagent_reduce(&sm, run.steps[:])
	testing.expect_value(t, len(sm.parent), 0) // the subagents' Read/Bash calls are not the parent's
	testing.expect_value(t, len(sm.rows), 2)
	if len(sm.rows) != 2 do return
	a, b := &sm.rows[0], &sm.rows[1]
	testing.expect_value(t, a.desc, "Read file a")
	testing.expect_value(t, b.desc, "Read file b")
	testing.expect_value(t, a.typ, "general-purpose")
	testing.expect_value(t, a.started, i64(1000)) // stamped once, kept through the in-place upgrade
	testing.expect_value(t, a.status, Subagent_Status.Done)
	testing.expect_value(t, b.status, Subagent_Status.Done)
	testing.expect_value(t, len(a.children), 1)
	testing.expect_value(t, a.children[0], "Read w/a.txt") // two path components, as the parent list shows them
	testing.expect_value(t, len(b.children), 2)
	if len(b.children) == 2 {
		testing.expect_value(t, b.children[0], "Read w/b.txt")
		testing.expect_value(t, b.children[1], "List .txt files in the subcap directory")
	}
	testing.expect_value(t, a.duration_ms, i64(3462))
	testing.expect(t, strings.has_prefix(a.report, "The file /w/a.txt exists"), "report is the handback text, not the bookkeeping note")
	testing.expect(t, !strings.contains(b.report, "agentId"), "no model bookkeeping in the report")
	testing.expect(t, strings.has_prefix(string(run.text[:]), "Both subagents finished"), "the reply is the main thread's text")
	// One result record per agent even though both task_notification and tool_result report it.
	rc := 0
	for s in run.steps do if subagent_record_kind(s) == 'R' do rc += 1
	testing.expect_value(t, rc, 2)
}

@(test)
test_subagents_background_fixture :: proc(t: ^testing.T) {
	run: Sub_Test_Run
	defer {delete(run.steps); delete(run.text); delete(run.refs)}
	sub_test_feed(&run, FIXTURE_SUB_BACKGROUND, 50)
	sm: Subagent_Msg
	defer subagent_msg_destroy(&sm)
	subagent_reduce(&sm, run.steps[:])
	testing.expect_value(t, len(sm.rows), 1)
	if len(sm.rows) != 1 do return
	r := &sm.rows[0]
	testing.expect(t, r.bg, "background launch")
	testing.expect_value(t, r.desc, "Count txt files")
	testing.expect_value(t, r.status, Subagent_Status.Done) // settled by the later task_notification
	testing.expect(t, strings.has_prefix(r.report, "There are 4"), "background report")
	testing.expect_value(t, len(r.children), 1)
}

// What a subagent writes on its way is kept with its steps, and its report is shown once.
@(test)
test_subagents_text_fixture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	run: Sub_Test_Run
	defer {delete(run.steps); delete(run.text); delete(run.refs)}

	// While it runs, the newest thing it said is what its line shows.
	so_far := string(FIXTURE_SUB_TEXT)
	so_far = so_far[:strings.index(so_far, `"task_updated"`)]
	so_far = so_far[:strings.last_index_byte(so_far, '\n')]
	sub_test_feed(&run, so_far, 50)
	{
		sm: Subagent_Msg
		defer subagent_msg_destroy(&sm)
		subagent_reduce(&sm, run.steps[:])
		if !testing.expect_value(t, len(sm.rows), 1) do return
		r := &sm.rows[0]
		testing.expect_value(t, r.status, Subagent_Status.Running)
		testing.expect_value(t, len(r.notes), 2)
		buf: [160]u8
		testing.expect(t, strings.has_prefix(subagent_detail(r, r.status, buf[:]), "I'll read note.txt from /w"), "its latest words")
	}

	clear(&run.steps); clear(&run.text); clear(&run.refs)
	sub_test_feed(&run, FIXTURE_SUB_TEXT, 50)
	sm: Subagent_Msg
	defer subagent_msg_destroy(&sm)
	subagent_reduce(&sm, run.steps[:])
	if !testing.expect_value(t, len(sm.rows), 1) do return
	r := &sm.rows[0]
	testing.expect_value(t, r.status, Subagent_Status.Done)
	testing.expect_value(t, len(r.children), 1)
	testing.expect_value(t, len(r.notes), 1) // its last message is the report; empty thinking is left out
	if len(r.notes) == 1 {
		testing.expect_value(t, r.notes[0].at, 0)
		testing.expect(t, !r.notes[0].thinking && strings.has_prefix(r.notes[0].text, "I'll read note.txt from the first"))
	}
	testing.expect(t, strings.contains(r.report, "alpha beta"))
	testing.expect_value(t, len(sm.parent), 0) // none of it is the chat's own step
	testing.expect(t, strings.has_prefix(string(run.text[:]), "The note contains"), "nor its answer")
}

@(test)
test_subagents_text_records :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long := strings.repeat("é", SUB_TEXT_MAX, context.temp_allocator)
	line := strings.concatenate({`{"type":"assistant","parent_tool_use_id":"a1","message":{"content":[{"type":"thinking","thinking":"Where is it?"},{"type":"text","text":"`, long, `"},{"type":"text","text":"  "}]}}`}, context.temp_allocator)
	ev, ok := parse_provider_stream_line(.Claude, line, context.temp_allocator)
	testing.expect(t, ok && ev.subagent_only)
	if !testing.expect_value(t, ev.tool_use_count, 2) do return // blank text is nothing
	steps := []string{
		subagent_make_record('S', {"a1", "100", "0", "general-purpose", "Look"}),
		ev.tool_uses[0].label, ev.tool_uses[1].label,
		subagent_make_record('R', {"a1", "done", "1000", long}),
	}
	sm: Subagent_Msg
	defer subagent_msg_destroy(&sm)
	subagent_reduce(&sm, steps)
	r := &sm.rows[0]
	testing.expect_value(t, len(r.report), len(long))
	testing.expect_value(t, len(r.notes), 1) // a cut copy of the report is still the report
	if len(r.notes) == 1 do testing.expect(t, r.notes[0].thinking && r.notes[0].text == "Where is it?")
}

@(test)
test_subagents_failed_fixture :: proc(t: ^testing.T) {
	run: Sub_Test_Run
	defer {delete(run.steps); delete(run.text); delete(run.refs)}
	sub_test_feed(&run, FIXTURE_SUB_FAILED, 50)
	sm: Subagent_Msg
	defer subagent_msg_destroy(&sm)
	subagent_reduce(&sm, run.steps[:])
	testing.expect_value(t, len(sm.rows), 1)
	if len(sm.rows) != 1 do return
	testing.expect_value(t, sm.rows[0].status, Subagent_Status.Failed)
	testing.expect(t, strings.contains(sm.rows[0].report, "not found"), "error text kept")
}

@(test)
test_subagents_reducer_grouping :: proc(t: ^testing.T) {
	S :: proc(id, desc: string) -> string {return subagent_make_record('S', {id, "100", "0", "general-purpose", desc})}
	C :: proc(pid, label: string, nested := "") -> string {return subagent_make_record('C', {pid, nested, label})}
	R :: proc(id, st, rep: string) -> string {return subagent_make_record('R', {id, st, "61000", rep})}
	steps := []string{
		"Let me split this up.",
		S("t1", "Fix all wording slop"),
		S("t2", "Run the test suite"),
		C("t1", "Read tooltips.odin"),
		C("t2", "Run tests"),
		C("t1", "Explore copy", "n1"), // nested Agent call
		C("n1", "Read settings_copy.odin"), // the nested agent's own call lands on t1
		R("t2", "failed", "## Tests\n\n**3 failed** in `remote_tests.odin`"),
		"Read main.odin",
		R("n1", "done", "nested result"), // nested result does not settle t1
	}
	sm: Subagent_Msg
	defer subagent_msg_destroy(&sm)
	subagent_reduce(&sm, steps)
	testing.expect_value(t, len(sm.parent), 2)
	testing.expect_value(t, sm.parent[1], "Read main.odin")
	testing.expect_value(t, len(sm.rows), 2)
	testing.expect_value(t, len(sm.rows[0].children), 3)
	testing.expect_value(t, sm.rows[0].status, Subagent_Status.Running)
	testing.expect_value(t, subagent_display_status(&sm.rows[0], false), Subagent_Status.Stopped)
	testing.expect_value(t, sm.rows[1].status, Subagent_Status.Failed)
	testing.expect_value(t, string(sm.rows[1].summary[:sm.rows[1].summary_len]), "3 failed in remote_tests.odin")

	// Expanded state survives a rebuild.
	sm.rows[1].expanded = true
	subagent_reduce(&sm, steps)
	testing.expect(t, sm.rows[1].expanded && !sm.rows[0].expanded, "expanded kept by id")

	// Parent activity while subagents run.
	buf: [ACTIVITY_LABEL_CAP]u8
	_, l1 := activity_from_steps(.Claude, steps[:4], .EN, buf[:])
	testing.expect_value(t, l1, "Running 2 subagents")
	_, l2 := activity_from_steps(.Claude, steps[:8], .EN, buf[:])
	testing.expect_value(t, l2, "Fix all wording slop")

	// Plain-text views.
	testing.expect_value(t, subagent_step_plain(steps[1]), "Subagent: Fix all wording slop")
	testing.expect_value(t, subagent_step_plain(steps[3]), "")
	testing.expect_value(t, subagent_step_plain(steps[7]), "Subagent failed: 3 failed in remote_tests.odin")
}

@(test)
test_subagent_result_slot_and_stamp :: proc(t: ^testing.T) {
	launch := subagent_make_record('S', {"a", "0", "0", "", ""})
	steps := []string{"x"}
	_, ok := subagent_result_slot(steps, subagent_make_record('R', {"a", "done", "0", ""}))
	testing.expect(t, !ok, "a result without a launch is not recorded (background shell tasks)")
	stamped := subagent_keep_stamp(launch, "", 77)
	f: [5]string
	subagent_fields(stamped, f[:])
	testing.expect_value(t, f[1], "77")
	up := subagent_keep_stamp(subagent_make_record('S', {"a", "0", "0", "Explore", "Find it"}), stamped, 99)
	subagent_fields(up, f[:])
	testing.expect_value(t, f[1], "77")
	testing.expect_value(t, f[4], "Find it")
	steps2 := []string{stamped, subagent_make_record('R', {"a", "done", "1", "old"})}
	ri, ok2 := subagent_result_slot(steps2, subagent_make_record('R', {"a", "done", "2", "new"}))
	testing.expect(t, ok2 && ri == 1, "later result replaces the earlier one")
}

@(test)
test_steps_list_follow :: proc(t: ^testing.T) {
	sm: Subagent_Msg
	y: f32 = 0
	steps_follow_update(&sm, &y, 100, true)
	testing.expect_value(t, y, f32(100)) // a live list starts at its newest row
	steps_follow_update(&sm, &y, 150, true)
	testing.expect_value(t, y, f32(150)) // follows new rows
	y = 90 // user scrolls up
	steps_follow_update(&sm, &y, 200, true)
	testing.expect_value(t, y, f32(90)) // stays put while rows append
	y = 200 // back at the bottom
	steps_follow_update(&sm, &y, 230, true)
	testing.expect_value(t, y, f32(230))
	done: Subagent_Msg
	z: f32 = 0
	steps_follow_update(&done, &z, 400, false)
	testing.expect_value(t, z, f32(0)) // a finished list opens at the top
}
