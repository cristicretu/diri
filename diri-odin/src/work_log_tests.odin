package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_work_log_meta_tokens :: proc(t: ^testing.T) {
	buf: [32]u8
	cases := [?]Step_Meta{{kind = .Narration}, {kind = .Read}, {kind = .Search}, {kind = .Command}, {kind = .Edit}, {kind = .Edit, add = 12, del = 3}, {kind = .Edit, add = 0, del = 7}, {kind = .Web}, {kind = .Other}}
	for m in cases {
		tok := step_meta_token(m, buf[:])
		testing.expectf(t, step_meta_parse(tok) == m, "%v → %q → %v", m, tok, step_meta_parse(tok))
	}
	testing.expect_value(t, step_meta_token({}, buf[:]), "")
	testing.expect(t, step_meta_parse("") == Step_Meta{})
	testing.expect(t, step_meta_parse("?") == Step_Meta{}, "an unknown token from a newer build reads as unknown")
}

@(test)
test_work_log_guess_old_labels :: proc(t: ^testing.T) {
	testing.expect_value(t, step_kind_guess("Read src/main.odin"), Step_Kind.Read)
	testing.expect_value(t, step_kind_guess("Edited scripts/x.py"), Step_Kind.Edit)
	testing.expect_value(t, step_kind_guess("Search title_for"), Step_Kind.Search)
	testing.expect_value(t, step_kind_guess("Run pnpm test"), Step_Kind.Command)
	testing.expect_value(t, step_kind_guess("Fetch github.com"), Step_Kind.Web)
	testing.expect_value(t, step_kind_guess("Failed: Run make"), Step_Kind.Command)
	testing.expect_value(t, step_kind_guess("Passed. I want to see the actual conversation, not just counts."), Step_Kind.Narration)
	testing.expect_value(t, step_kind_guess("Inspect private title helper"), Step_Kind.Command) // a Bash description
	testing.expect_value(t, step_kind_guess("Updated plan"), Step_Kind.Other)
	// Through a tool path a label is never the agent's words.
	testing.expect_value(t, step_tool_kind_from_label("Inspect private title helper"), Step_Kind.Other)
}

@(test)
test_work_log_claude_meta :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	parse :: proc(s: string) -> json.Object {
		v, _ := json.parse_string(s, allocator = context.temp_allocator)
		return v.(json.Object)
	}
	testing.expect_value(t, claude_tool_step_meta("Bash", parse(`{"description":"Inspect private title helper","command":"rg x"}`), true).kind, Step_Kind.Command)
	m := claude_tool_step_meta("Edit", parse(`{"file_path":"/a/b.odin","old_string":"a\nb\nc\nd","new_string":"a\nB\nX\nc\nd"}`), true)
	testing.expect_value(t, m.kind, Step_Kind.Edit)
	testing.expect_value(t, m.add, 2) // B, X
	testing.expect_value(t, m.del, 1) // b
	w := claude_tool_step_meta("Write", parse(`{"file_path":"/a/new.py","content":"one\ntwo\nthree\n"}`), true)
	testing.expect_value(t, w.add, 3)
	me := claude_tool_step_meta("MultiEdit", parse(`{"edits":[{"old_string":"x","new_string":"y"},{"old_string":"","new_string":"p\nq"}]}`), true)
	testing.expect_value(t, me.add, 3)
	testing.expect_value(t, me.del, 1)
	testing.expect_value(t, claude_tool_step_meta("mcp__diri__x", nil, false).kind, Step_Kind.Other)

	// The parser carries the kind on the tool use.
	ev, ok := parse_provider_stream_line(.Claude, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-1","name":"Bash","input":{"description":"Run unit tests","command":"pnpm test"}},{"type":"tool_use","id":"tu-2","name":"Edit","input":{"file_path":"/r/src/a.odin","old_string":"x","new_string":"y\nz"}}]}}`, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, ev.tool_uses[0].meta.kind, Step_Kind.Command)
	testing.expect_value(t, ev.tool_uses[1].meta.kind, Step_Kind.Edit)
	testing.expect_value(t, ev.tool_uses[1].meta.add, 2)
}

WL_SAMPLE := [?]string{
	"Send answers down to the asking child; frame the first prompt.",
	"Inspect private title helper",
	"Read src/term_family.odin",
	"Read src/term_family_app.odin",
	"Search title_for",
	"Edited src/term_family.odin",
	"Expose title helper and re-check",
	"Compiles. Adding tests for the two-way routing and for loops, then an end-to-end ping-pong on the real CLI.",
	"Edited src/term_family_tests.odin",
	"Add and run routing tests",
	"Edited scripts/claude_live_turns_e2e.py",
	"Rebuild and run the ping-pong e2e",
	"Passed. I want to see the actual conversation, not just counts.",
	"Show the parent and child transcripts",
	"Full tests, cross checks and all e2e",
	"The terminal end-to-end checks need two builds with different tags. Making a second one.",
	"Build second tag and run terminal family e2e",
}

WL_SAMPLE_META := [?]Step_Meta{
	{kind = .Narration}, {kind = .Command}, {kind = .Read}, {kind = .Read}, {kind = .Search},
	{kind = .Edit, add = 12, del = 3}, {kind = .Command}, {kind = .Narration}, {kind = .Edit, add = 86},
	{kind = .Command}, {kind = .Edit, add = 41, del = 7}, {kind = .Command}, {kind = .Narration},
	{kind = .Command}, {kind = .Command}, {kind = .Narration}, {kind = .Command},
}

@(test)
test_work_log_grouping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	items := make([dynamic]Wl_Item, context.temp_allocator)
	work_log_build(WL_SAMPLE[:], WL_SAMPLE_META[:], &items)
	kinds := make([dynamic]Wl_Item_Kind, context.temp_allocator)
	for it in items do append(&kinds, it.kind)
	want := [?]Wl_Item_Kind{.Sentence, .Group, .Action, .Action, .Sentence, .Action, .Action, .Action, .Action, .Sentence, .Group, .Sentence, .Action}
	testing.expect_value(t, len(kinds), len(want))
	if len(kinds) == len(want) {
		for k, i in want do testing.expectf(t, kinds[i] == k, "item %d: %v, want %v", i, kinds[i], k)
	}
	g := items[1]
	testing.expect_value(t, g.n, 4)
	testing.expect(t, g.reads == 2 && g.searches == 1 && g.runs == 1, "the first group counts each kind")
	testing.expect(t, g.under, "actions after a sentence sit under it")
	buf: [160]u8
	testing.expect_value(t, wl_group_summary(g, .EN, buf[:]), "Read 2 files, searched once and ran a command")
	testing.expect_value(t, wl_group_summary(items[10], .EN, buf[:]), "Ran 2 commands")

	// Old steps without kinds group the same way from their labels.
	clear(&items)
	work_log_build(WL_SAMPLE[:], nil, &items)
	testing.expect_value(t, len(items), len(want))

	// Subagent records are not log lines.
	rec := subagent_make_record('S', {"a1", "0", "0", "general", "Look around"})
	mixed := [?]string{"Read a.odin", rec, "Read b.odin"}
	clear(&items)
	work_log_build(mixed[:], nil, &items)
	testing.expect_value(t, len(items), 2)
}

@(test)
test_work_log_list_leaves_out_step_in_flight :: proc(t: ^testing.T) {
	testing.expect_value(t, len(work_log_list_steps(WL_SAMPLE[:], true)), len(WL_SAMPLE) - 1)
	testing.expect_value(t, len(work_log_list_steps(WL_SAMPLE[:], false)), len(WL_SAMPLE))
	one := [?]string{"Run make"}
	h, _, foldable := measure_work_log(one[:], nil, 600, {running = true}, .Default, nil)
	testing.expect_value(t, h, WL_HEAD_H) // only the header: the step is in it
	testing.expect(t, !foldable)
	short := [?]string{"Read a.odin"}
	h, _, foldable = measure_work_log(short[:], nil, 600, {}, .Default, nil)
	testing.expect(t, !foldable && h > WL_HEAD_H, "one line is shown, not folded")
	_, _, foldable = measure_work_log(WL_SAMPLE[:], WL_SAMPLE_META[:], 600, {}, .Default, nil)
	testing.expect(t, foldable)
}

@(test)
test_work_log_collapsed_foldability_edge_cases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// 100 consecutive reads fold into one group row, which is not foldable.
	reads := make([]string, 100, context.temp_allocator)
	metas := make([]Step_Meta, 100, context.temp_allocator)
	for i in 0 ..< 100 {
		reads[i] = "Read src/a.odin"
		metas[i] = {kind = .Read}
	}
	h, _, foldable := measure_work_log(reads, metas, 600, {}, .Default, nil)
	testing.expect(t, !foldable && h > WL_HEAD_H, "one folded group stays inline")

	// Whitespace-only narration steps produce zero lines and must not falsely trigger folding.
	blanks := [?]string{"   ", "\t", "  "}
	blank_metas := [?]Step_Meta{{kind = .Narration}, {kind = .Narration}, {kind = .Narration}}
	_, _, foldable = measure_work_log(blanks[:], blank_metas[:], 600, {}, .Default, nil)
	testing.expect(t, !foldable, "blank sentences are not foldable")

	// A single long narration sentence wrapping to 3+ lines is foldable.
	long_sent := [?]string{strings.repeat("word ", 80, context.temp_allocator)}
	long_meta := [?]Step_Meta{{kind = .Narration}}
	h, _, foldable = measure_work_log(long_sent[:], long_meta[:], 260, {}, .Default, nil)
	testing.expect(t, foldable && h == WL_HEAD_H, "multi-line sentence folds")

	// Three non-empty items always fold even without wrapping later steps.
	three := [?]string{"Checked the cache.", "Read src/a.odin", "Edited src/a.odin"}
	three_meta := [?]Step_Meta{{kind = .Narration}, {kind = .Read}, {kind = .Edit}}
	h, _, foldable = measure_work_log(three[:], three_meta[:], 600, {}, .Default, nil)
	testing.expect(t, foldable && h == WL_HEAD_H, "three items fold")
}

@(test)
test_work_log_long_steps_stay_within_120hz_budget :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Regression: long unbroken narration steps (>128 B, bypassing the platform shape cache) in a
	// 400-step work log used to re-run linear byte-by-byte CoreText wrapping on every scroll frame
	// even when collapsed (~40 ms/frame).
	N :: 400
	steps := make([]string, N, context.temp_allocator)
	metas := make([]Step_Meta, N, context.temp_allocator)
	long_tok := strings.repeat("a", 240, context.temp_allocator)
	for i in 0 ..< N {
		if i % 20 == 0 {
			steps[i] = fmt.tprintf("Updated %s_%d", long_tok, i)
			metas[i] = {kind = .Narration}
		} else if i % 5 == 0 {
			steps[i] = fmt.tprintf("Edited src/mod_%d.odin", i)
			metas[i] = {kind = .Edit, add = 3, del = 1}
		} else {
			steps[i] = fmt.tprintf("Read src/mod_%d.odin", i)
			metas[i] = {kind = .Read}
		}
	}

	// Verify wl_wrap splits the long unbroken token cleanly without exceeding width.
	lines: [8]string
	ln := wl_wrap(steps[0], 600, 14, &lines)
	testing.expectf(t, ln >= 2 && ln <= len(lines), "expected multi-line wrap, got %d", ln)
	for s in lines[:ln] {
		testing.expect(t, len(s) > 0, "wrapped line non-empty")
		testing.expectf(t, measure_text(s, 14) <= 601, "wrapped line fits: %.1f > 600", measure_text(s, 14))
	}

	th := theme_build(.Neutral, true, false)
	quads := make([]Quad, 4096, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 800, 800}}

	// Collapsed: 10 frames of measure + draw must stay well under a single 120 Hz frame (8.33 ms).
	a_col := Work_Log_Args{worked_secs = 4497, expanded = false, locale = .EN}
	t0 := time.tick_now()
	for _ in 0 ..< 10 {
		dl.count = 0
		h, _, foldable := measure_work_log(steps, metas, 620, a_col, .Default, nil)
		testing.expect(t, foldable && h == WL_HEAD_H)
		_ = draw_work_log(&dl, Rect{20, 20, 620, h}, steps, metas, a_col, nil, 0, 0, &th, .Default, -1, -1, true)
	}
	col_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expectf(t, col_ms < 20.0, "10 collapsed work_log frames took %.2f ms (want < 20 ms)", col_ms)

	// Expanded: warm frames after the first must also stay well within budget (10 frames used to
	// take ~1,800 ms; worker threads bypass wrap_cache, so keep headroom for slower CI runners).
	a_exp := Work_Log_Args{worked_secs = 4497, expanded = true, locale = .EN}
	h0, _, _ := measure_work_log(steps, metas, 620, a_exp, .Default, nil)
	dl.count = 0
	_ = draw_work_log(&dl, Rect{20, 20, 620, h0}, steps, metas, a_exp, nil, 0, 0, &th, .Default, -1, -1, true)
	t1 := time.tick_now()
	for _ in 0 ..< 10 {
		dl.count = 0
		h, _, _ := measure_work_log(steps, metas, 620, a_exp, .Default, nil)
		_ = draw_work_log(&dl, Rect{20, 20, 620, h}, steps, metas, a_exp, nil, 0, 0, &th, .Default, -1, -1, true)
	}
	exp_ms := time.duration_milliseconds(time.tick_since(t1))
	testing.expectf(t, exp_ms < 120.0, "10 warm expanded work_log frames took %.2f ms (want < 120 ms)", exp_ms)
}

@(test)
test_work_log_state_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	m: Store_Message
	for s, i in WL_SAMPLE[:5] {
		append(&m.steps, strings.clone(s))
		msg_step_meta_set(&m, i, WL_SAMPLE_META[i])
	}
	append(&m.steps, strings.clone("No kind yet"))
	defer store_message_destroy(&m)
	sb := strings.builder_make(context.temp_allocator)
	store_message_write_json(&sb, &m)
	js := strings.to_string(sb)
	testing.expect(t, strings.contains(js, `"step_meta":["n","c","r","r","s"]`), js)
	v, err := json.parse_string(js, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	back := store_message_from_json(v.(json.Object))
	defer store_message_destroy(&back)
	testing.expect_value(t, len(back.step_meta), 5)
	for i in 0 ..< 5 do testing.expect(t, back.step_meta[i] == WL_SAMPLE_META[i])
	testing.expect_value(t, step_meta_at(back.steps[:], back.step_meta[:], 5).kind, Step_Kind.Command) // guessed

	// State written before kinds existed loads with none, and the log reads them from labels.
	old_js := `{"from_user":false,"model_id":"claude-opus-5-5","text":"done","steps":["Read src/a.odin","Passed."]}`
	ov, _ := json.parse_string(old_js, allocator = context.temp_allocator)
	old := store_message_from_json(ov.(json.Object))
	defer store_message_destroy(&old)
	testing.expect_value(t, len(old.step_meta), 0)
	testing.expect_value(t, step_meta_at(old.steps[:], old.step_meta[:], 1).kind, Step_Kind.Narration)

	// The client's step event carries it; an older daemon's does not.
	testing.expect(t, step_meta_parse("e+86-0") == Step_Meta{kind = .Edit, add = 86})

	// Chain hashes see a kind change.
	h0 := store_message_chain(1, &m)
	m.step_meta[1].kind = .Read
	testing.expect(t, store_message_chain(1, &m) != h0)
}

@(test)
test_work_log_kinds_survive_journal_replay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-wl-journal-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	journal_daemon_boot(&d, jdir)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-wl"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	journal_daemon_turn_begin(&d, th, 0, 1)
	daemon_save_state(&d) // the state before any step
	m := &th.messages[1]
	_ = msg_step_append(m, "Looking at the helper.", {kind = .Narration})
	_ = msg_step_append(m, "Inspect private title helper", {kind = .Command})
	_ = msg_step_append(m, "Edited src/a.odin", {kind = .Edit, add = 4, del = 1})
	d.journal.last_flush = {}
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-wl"), msg_idx = 1, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	journal_daemon_tick(&d)
	// Killed: no save. The next daemon replays the journal over the old state.
	for &j in d.jobs do daemon_job_destroy(&j)
	delete(d.jobs)
	journal_daemon_close(&d)
	store_state_destroy(&d.state)

	n: Daemon
	n.listen_fd = -1
	n.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&n.state)
	store_state_load(n.state_path, &n.state)
	_ = journal_daemon_boot(&n, jdir)
	defer {
		journal_daemon_close(&n)
		store_state_destroy(&n.state)
	}
	ti := store_find_thread(&n.state, "t-wl")
	testing.expect(t, ti >= 0)
	if ti < 0 do return
	nm := &n.state.threads[ti].messages[1]
	testing.expect_value(t, len(nm.steps), 3)
	testing.expect_value(t, len(nm.step_meta), 3)
	if len(nm.step_meta) == 3 {
		testing.expect_value(t, nm.step_meta[0].kind, Step_Kind.Narration)
		testing.expect_value(t, nm.step_meta[1].kind, Step_Kind.Command)
		testing.expect(t, nm.step_meta[2] == Step_Meta{kind = .Edit, add = 4, del = 1})
	}
}

// PNGs: odin test src ... -define:WL_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_work_log_png
WL_PNG_OUT :: #config(WL_PNG_OUT, "")

@(test)
test_work_log_png :: proc(t: ^testing.T) {
	when WL_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(WL_PNG_OUT)
	Shot :: struct {name: string, a: Work_Log_Args, open_first: bool, reply: bool, sweep: f32, old: bool}
	shots := [?]Shot{
		{"done-collapsed", {worked_secs = 362}, false, true, 0, false},
		{"done-expanded", {worked_secs = 362, expanded = true}, false, true, 0, false},
		{"done-group-open", {worked_secs = 362, expanded = true}, true, false, 0, false},
		{"live-collapsed", {running = true, live_label = "Build second tag and run terminal family e2e", live_meta = "6m 2s", show_loader = true}, false, false, 0.45, false},
		{"live-expanded", {running = true, expanded = true, live_label = "Build second tag and run terminal family e2e", live_meta = "6m 2s", show_loader = true}, false, false, 0.45, false},
		{"old-chat-no-kinds", {worked_secs = 362, expanded = true}, false, false, 0, true},
	}
	W :: f32(720)
	for dark in ([2]bool{true, false}) {
		for s in shots {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			H :: f32(760)
			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			th := theme_build(.Neutral, dark, false)
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			key := u64(0xC0FFEE) + u64(len(s.name))
			sm := sub_slot(key, true)
			clear(&sm.open_groups)
			if s.open_first do append(&sm.open_groups, 1)
			sm.live_n, sm.live_t = len(WL_SAMPLE), 10 - f64(s.sweep * WL_SWEEP_S)
			a := s.a
			a.locale = .EN
			metas: []Step_Meta = s.old ? nil : WL_SAMPLE_META[:]
			x, y, w := f32(32), f32(28), W - 64
			h, _, _ := measure_work_log(WL_SAMPLE[:], metas, w, a, .Default, sm.open_groups[:])
			_ = draw_work_log(&dl, Rect{x, y, w, h}, WL_SAMPLE[:], metas, a, sm, key, 10, &th, .Default, -1, -1, true)
			y += h + 10
			if s.reply {
				// The reply under it, to check the log's sentences do not read as the answer.
				sz := size_metrics(.Default)
				y += words_layout_or_draw_metal(&dl, "The terminal family e2e passes on both tags. Two builds with different tags now run side by side, and the parent and child transcripts show the full ping-pong.", false, x, y, w, sz, &th, false, "", "", -1, -1, true) + 8
			}
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/%s-%s.png", WL_PNG_OUT, s.name, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, min(H, y + 24), &bg[0]), path)
		}
	}
	// The sweep over a new step in flight, frame by frame (one tile per 110 ms of WL_SWEEP_S).
	os.make_directory(fmt.tprintf("%s/sweep", WL_PNG_OUT))
	for f in 0 ..= 10 {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		SW, SH :: f32(480), f32(44)
		dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, SW, SH}}
		th := theme_build(.Neutral, true, false)
		draw_rect(&dl, Rect{0, 0, SW, SH}, th.surfaces[0], 0)
		key := u64(0x5EE9)
		sm := sub_slot(key, true)
		sm.live_n, sm.live_t = len(WL_SAMPLE), 0
		a := Work_Log_Args{running = true, live_label = "Build second tag and run terminal family e2e", live_meta = "6m 2s", show_loader = true, locale = .EN}
		_ = draw_work_log(&dl, Rect{12, 9, SW - 24, WL_HEAD_H}, WL_SAMPLE[:], WL_SAMPLE_META[:], a, sm, key, f64(f32(f) * WL_SWEEP_S / 10), &th, .Default, -1, -1, true)
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/sweep/frame_%04d.png", WL_PNG_OUT, f)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, SW, SH, &bg[0]), path)
	}
}
