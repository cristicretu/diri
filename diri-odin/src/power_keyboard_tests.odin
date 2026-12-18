package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ── 1. MRU session switcher tests ────────────────────────────────────────────

@(test)
test_mru_stack_ordering_pruning_and_switcher_lifecycle :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	saved_mru := g_mru
	saved_a: [3]Agent_Thread
	for i in 0 ..< 3 do saved_a[i] = g_app.agents[i]
	saved_agent_count := g_app.agent_count
	saved_active := g_app.active_agent
	saved_g0 := g_app.groups[0]
	saved_group_count := g_app.group_count
	defer {
		g_mru = saved_mru
		for i in 0 ..< 3 do g_app.agents[i] = saved_a[i]
		g_app.agent_count = saved_agent_count
		g_app.active_agent = saved_active
		g_app.groups[0] = saved_g0
		g_app.group_count = saved_group_count
	}

	// Pure MRU stack push & deduplication.
	st: Mru_Switcher
	mru_push(&st, "s-1")
	mru_push(&st, "s-2")
	mru_push(&st, "s-3")
	mru_push(&st, "s-1") // moves s-1 back to front without duplicating
	testing.expect_value(t, st.stack_n, 3)
	testing.expect_value(t, string(st.stack[0].buf[:st.stack[0].len]), "s-1")
	testing.expect_value(t, string(st.stack[1].buf[:st.stack[1].len]), "s-3")
	testing.expect_value(t, string(st.stack[2].buf[:st.stack[2].len]), "s-2")

	// Pruning closed sessions preserves remaining MRU order.
	mru_prune(&st, []string{"s-1", "s-2"})
	testing.expect_value(t, st.stack_n, 2)
	testing.expect_value(t, string(st.stack[0].buf[:st.stack[0].len]), "s-1")
	testing.expect_value(t, string(st.stack[1].buf[:st.stack[1].len]), "s-2")

	// Live App_State switcher interaction: Ctrl+Tab -> Tab -> Ctrl release commits.
	g_mru = {}
	g_app.group_count = 1
	g_app.groups[0] = {}
	g_app.groups[0].name_len = copy(g_app.groups[0].name_buf[:], "dirijor")
	g_app.agent_count = 3
	for i in 0 ..< 3 {
		g_app.agents[i] = {}
		g_app.agents[i].group = 0
		g_app.agents[i].data = Chat_Data{}
		id := fmt.tprintf("s-%d", i + 1)
		g_app.agents[i].id_len = copy(g_app.agents[i].id_buf[:], id)
		title := fmt.tprintf("Session %d", i + 1)
		g_app.agents[i].title_len = copy(g_app.agents[i].title_buf[:], title)
		g_app.agents[i].sort_ts = i64(100 + i)
	}
	_ = app_set_active(&g_app, 0) // visit s-1
	_ = app_set_active(&g_app, 1) // visit s-2
	_ = app_set_active(&g_app, 2) // visit s-3 -> MRU: s-3, s-2, s-1

	// Ctrl+Tab opens with second-most-recent (s-2, index 1) highlighted.
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL}), "Ctrl+Tab opens switcher")
	testing.expect(t, mru_is_open(), "switcher open")
	testing.expect_value(t, g_mru.row_n, 3)
	testing.expect_value(t, g_mru.selected, 1)
	testing.expect_value(t, string(g_mru.rows[1].id_buf[:g_mru.rows[1].id_len]), "s-2")

	// Tapping Tab advances to index 2 (s-1); Shift+Tab reverses back to index 1 (s-2).
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL}), "Tab advances")
	testing.expect_value(t, g_mru.selected, 2)
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL | MOD_SHIFT}), "Shift+Tab reverses")
	testing.expect_value(t, g_mru.selected, 1)

	// Releasing Ctrl switches to s-2 and closes.
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Up, key = .Unknown, mods = 0, phase = KEY_PHASE_MOD_RELEASE}), "Ctrl release commits")
	testing.expect(t, !mru_is_open(), "switcher closed")
	testing.expect_value(t, app_active_thread_id(&g_app), "s-2")

	// Esc cancels without changing active session.
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL}), "re-open switcher")
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Escape, mods = 0}), "Esc cancels")
	testing.expect(t, !mru_is_open(), "closed on Esc")
	testing.expect_value(t, app_active_thread_id(&g_app), "s-2")

	// Return commits selected session.
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL | MOD_SHIFT}), "Ctrl+Shift+Tab selects last")
	testing.expect_value(t, g_mru.selected, 2)
	testing.expect(t, mru_event(&g_app, Event{kind = .Key_Down, key = .Enter, mods = 0}), "Return commits")
	testing.expect(t, !mru_is_open(), "closed on Return")
	testing.expect_value(t, app_active_thread_id(&g_app), "s-1")
}

// ── 2. Keybindings conflict-free resolution for power commands ───────────────

@(test)
test_power_keyboard_bindings_resolution :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := new(Keys_State)
	defer {keys_destroy(k); free(k)}
	keys_load_text(k, "")
	testing.expect_value(t, len(k.problems), 0)

	chat := Keys_Ctx{.Chat}
	term := Keys_Ctx{.Terminal}
	dlg  := Keys_Ctx{.Chat, .Dialog}

	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL}, chat, .Early), Key_Cmd.Session_Mru_Next)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Tab, mods = MOD_CTRL | MOD_SHIFT}, term, .Early), Key_Cmd.Session_Mru_Previous)

	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Up, mods = MOD_CTRL | MOD_SHIFT}, chat, .Late), Key_Cmd.Chat_Prev_Turn)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Down, mods = MOD_CTRL | MOD_SHIFT}, chat, .Late), Key_Cmd.Chat_Next_Turn)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Up, mods = MOD_CTRL | MOD_SHIFT}, term, .Late), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Down, mods = MOD_CTRL | MOD_SHIFT}, dlg, .Late), Key_Cmd.None)

	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Comma, mods = MOD_CTRL | MOD_SHIFT}, chat, .Late), Key_Cmd.Effort_Decrease)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Period, mods = MOD_CTRL | MOD_SHIFT}, chat, .Late), Key_Cmd.Effort_Increase)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Comma, mods = MOD_CTRL | MOD_SHIFT}, term, .Late), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Period, mods = MOD_CTRL | MOD_SHIFT}, dlg, .Late), Key_Cmd.None)

	// Existing Settings_Open (cmd+,) and Session_Previous/Next (cmd+up/down) remain untouched.
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Comma, mods = MOD_CMD}, chat, .Late), Key_Cmd.Settings_Open)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Up, mods = MOD_CMD}, chat, .Early), Key_Cmd.Session_Previous)
	testing.expect_value(t, keys_resolve(k, Event{kind = .Key_Down, key = .Down, mods = MOD_CMD}, chat, .Early), Key_Cmd.Session_Next)
}

// ── 3. Turn jump calculation & Esc precedence ────────────────────────────────

@(test)
test_turn_jump_calculation_and_escape_precedence :: proc(t: ^testing.T) {
	ys := [?]f32{20.0, 420.0, 880.0, 1400.0}
	max_off: f32 = 1600.0

	// Starting at bottom (1500), step backward through every turn.
	idx, ty, ok := turn_jump_target(ys[:], 1500.0, max_off, -1)
	testing.expect(t, ok && idx == 3 && ty == 1384.0, "jump to turn 3")

	idx, ty, ok = turn_jump_target(ys[:], ty, max_off, -1)
	testing.expect(t, ok && idx == 2 && ty == 864.0, "jump to turn 2")

	idx, ty, ok = turn_jump_target(ys[:], ty, max_off, -1)
	testing.expect(t, ok && idx == 1 && ty == 404.0, "jump to turn 1")

	idx, ty, ok = turn_jump_target(ys[:], ty, max_off, -1)
	testing.expect(t, ok && idx == 0 && ty == 4.0, "jump to turn 0")

	// Already at first turn -> previous is a no-op.
	_, _, ok = turn_jump_target(ys[:], ty, max_off, -1)
	testing.expect(t, !ok, "no-op before first turn")

	// Step forward from first turn to turn 1, 2, 3, then no-op.
	idx, ty, ok = turn_jump_target(ys[:], 4.0, max_off, 1)
	testing.expect(t, ok && idx == 1 && ty == 404.0, "next to turn 1")

	idx, ty, ok = turn_jump_target(ys[:], ty, max_off, 1)
	testing.expect(t, ok && idx == 2 && ty == 864.0, "next to turn 2")

	idx, ty, ok = turn_jump_target(ys[:], ty, max_off, 1)
	testing.expect(t, ok && idx == 3 && ty == 1384.0, "next to turn 3")

	_, _, ok = turn_jump_target(ys[:], ty, max_off, 1)
	testing.expect(t, !ok, "no-op after last turn")

	// Esc precedence: IME > Find bar > Composer text selection > Stop running turn.
	testing.expect_value(t, chat_escape_decide(true, true, true, false, true), Chat_Escape_Action.None)
	testing.expect_value(t, chat_escape_decide(true, true, true, false, false), Chat_Escape_Action.Close_Find)
	testing.expect_value(t, chat_escape_decide(false, true, true, false, false), Chat_Escape_Action.Clear_Composer_Selection)
	testing.expect_value(t, chat_escape_decide(false, false, true, false, false), Chat_Escape_Action.Stop_Turn)
	testing.expect_value(t, chat_escape_decide(false, false, true, true, false), Chat_Escape_Action.None)
	testing.expect_value(t, chat_escape_decide(false, false, false, false, false), Chat_Escape_Action.None)
}

// ── 4. Reasoning effort stepping ─────────────────────────────────────────────

@(test)
test_effort_step_cycles_supported_levels_and_skips_unsupported :: proc(t: ^testing.T) {
	saved_cl := effort_selected(.Claude)
	saved_gm := effort_selected(.Gemini)
	defer {
		effort_select(.Claude, saved_cl)
		effort_select(.Gemini, saved_gm)
	}

	// Unsupported model -> no-op.
	no_eff := Model_Spec{id = "plain-model", provider = .Claude, efforts = {}}
	effort_select(.Claude, .Default)
	_, ch := effort_step(no_eff, 1)
	testing.expect(t, !ch, "model without efforts is a no-op")
	_, ch = effort_step(no_eff, -1)
	testing.expect(t, !ch, "model without efforts decrease is a no-op")

	// Model with Default + Low/Medium/High/Max.
	opus := Model_Spec{
		id       = "claude-opus-test",
		provider = .Claude,
		efforts  = {.Low, .Medium, .High, .Max},
	}
	effort_select(.Claude, .Default)

	// Already at lowest (Default) -> decrease is no-op.
	_, ch = effort_step(opus, -1)
	testing.expect(t, !ch, "decrease at Default is no-op")

	want_up := [?]Effort_Level{.Low, .Medium, .High, .Max}
	for w in want_up {
		got, ok := effort_step(opus, 1)
		testing.expect(t, ok && got == w, "step up matches level")
		testing.expect_value(t, effort_selected(.Claude), w)
	}
	// Already at Max -> increase is no-op.
	_, ch = effort_step(opus, 1)
	testing.expect(t, !ch, "increase at Max is no-op")

	// Step back down to Default.
	want_down := [?]Effort_Level{.High, .Medium, .Low, .Default}
	for w in want_down {
		got, ok := effort_step(opus, -1)
		testing.expect(t, ok && got == w, "step down matches level")
	}

	// Variant model with explicit default_effort (no Default row).
	variant := Model_Spec{
		id             = "gemini-variant",
		provider       = .Gemini,
		efforts        = {.Low, .High},
		default_effort = .Low,
	}
	effort_select(.Gemini, .Default)
	got, ok := effort_step(variant, 1)
	testing.expect(t, ok && got == .High, "variant steps from default_effort Low to High")
	got, ok = effort_step(variant, -1)
	testing.expect(t, ok && got == .Low, "variant steps back to Low")
}

// ── 5. Queued follow-up message reorder (slice + daemon) ─────────────────────

@(test)
test_queued_followup_reorder_client_and_daemon :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Pure slice reordering + bounds checks + steer invariant.
	qs := [3]Queued_Message{
		{id = "q-1", prompt = "First", steer = true},
		{id = "q-2", prompt = "Second", steer = false},
		{id = "q-3", prompt = "Third", steer = false},
	}
	testing.expect(t, !queue_reorder_slice(qs[:], 0, -1), "cannot move first up")
	testing.expect(t, !queue_reorder_slice(qs[:], 2, 1), "cannot move last down")
	testing.expect(t, queue_reorder_slice(qs[:], 2, -1), "move q-3 up")
	testing.expect_value(t, qs[1].id, "q-3")
	testing.expect_value(t, qs[2].id, "q-2")
	testing.expect(t, qs[0].steer && !qs[1].steer && !qs[2].steer, "steer flags intact")

	// Crossing steered boundary preserves slot steer priority so steered prefix stays contiguous.
	testing.expect(t, queue_reorder_slice(qs[:], 1, -1), "move q-3 to slot 0")
	testing.expect_value(t, qs[0].id, "q-3")
	testing.expect_value(t, qs[1].id, "q-1")
	testing.expect(t, qs[0].steer && !qs[1].steer, "slot 0 stays steered, slot 1 waiting")

	// Daemon op "reorder_queued" persists the new send order cleanly.
	dir := fmt.aprintf("%s/diri-qreorder-%d", TEST_TMP, time.tick_now()._nsec)
	defer delete(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		delete(d.reap_pids)
		delete(d.state_path)
		store_state_destroy(&d.state)
		free(d)
	}
	d.state_path = strings.clone(fmt.tprintf("%s/state.json", dir))
	append(&d.state.threads, Store_Thread{id = strings.clone("t-ord"), title = strings.clone("Order test"), cwd = strings.clone(dir)})
	spec := model_spec_by_id("claude-opus-5-5")
	id1 := strings.clone(daemon_enqueue_message(d, 0, spec, "Run tests", dir, nil), context.temp_allocator)
	id2 := strings.clone(daemon_enqueue_message(d, 0, spec, "Check lint", dir, nil), context.temp_allocator)
	id3 := strings.clone(daemon_enqueue_message(d, 0, spec, "Open PR", dir, nil), context.temp_allocator)

	daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"reorder_queued","thread_id":"t-ord","queue_id":"%s","delta":-1}}`, id3))
	testing.expect_value(t, d.state.threads[0].queued[0].id, id1)
	testing.expect_value(t, d.state.threads[0].queued[1].id, id3)
	testing.expect_value(t, d.state.threads[0].queued[2].id, id2)

	daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"reorder_queued","thread_id":"t-ord","queue_id":"%s","delta":1}}`, id1))
	testing.expect_value(t, d.state.threads[0].queued[0].id, id3)
	testing.expect_value(t, d.state.threads[0].queued[1].id, id1)
	testing.expect_value(t, d.state.threads[0].queued[2].id, id2)
}

// ── 6. :skill discovery, frontmatter stripping & inline expansion ────────────

@(test)
test_skill_frontmatter_stripping_discovery_and_expansion :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	defer skill_test_clear_cache()

	// 1. Trigger detection rules.
	q, st0, ok := skill_query_at_cursor(":", 1)
	testing.expect(t, ok && q == "" && st0 == 0, "bare : at start triggers")

	q, st0, ok = skill_query_at_cursor("please :code-rev", 16)
	testing.expect(t, ok && q == "code-rev" && st0 == 7, ":query after space triggers")

	q, st0, ok = skill_query_at_cursor("line 1\n:anti", 12)
	testing.expect(t, ok && q == "anti" && st0 == 7, ":query after newline triggers")

	_, _, ok = skill_query_at_cursor("foo:bar", 7)
	testing.expect(t, !ok, "mid-word colon does not trigger")

	_, _, ok = skill_query_at_cursor("https://example.com", 6)
	testing.expect(t, !ok, "URL colon does not trigger")

	_, _, ok = skill_query_at_cursor("12:30", 5)
	testing.expect(t, !ok, "time colon does not trigger")

	_, _, ok = skill_query_at_cursor("::foo", 5)
	testing.expect(t, !ok, "double colon does not trigger")

	// 2. YAML frontmatter stripping.
	with_fm := "---\nname: code-review\ndescription: Review a diff carefully\n---\n\nCheck every changed file for:\n1. Correctness\n2. Edge cases\n"
	testing.expect_value(t, skill_strip_frontmatter(with_fm), "Check every changed file for:\n1. Correctness\n2. Edge cases")

	with_bom := "\xef\xbb\xbf---\nname: bom\n...\nTrimmed body\n"
	testing.expect_value(t, skill_strip_frontmatter(with_bom), "Trimmed body")

	plain := "# Plain skill\nNo frontmatter here.\n"
	testing.expect_value(t, skill_strip_frontmatter(plain), "# Plain skill\nNo frontmatter here.")

	unclosed := "---\nname: broken\nstill here\n"
	testing.expect_value(t, skill_strip_frontmatter(unclosed), "---\nname: broken\nstill here")

	// 3. Disk discovery across project + home (.claude/skills, .agents/skills) with project override.
	root := fmt.aprintf("%s/diri-skill-%d", TEST_TMP, time.tick_now()._nsec)
	defer delete(root)
	home := fmt.tprintf("%s/home", root)
	proj := fmt.tprintf("%s/home/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))
	_ = os.make_directory_all(fmt.tprintf("%s/.claude/skills/review", proj))
	_ = os.make_directory_all(fmt.tprintf("%s/.agents/skills/anti-slop", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.claude/skills/review", home))
	defer os.remove_all(root)

	proj_skill_path := fmt.tprintf("%s/.claude/skills/review/SKILL.md", proj)
	_ = os.write_entire_file(proj_skill_path, "---\nname: review\ndescription: Project diff review checklist\n---\n\nReview the staged diff for regressions and missing tests.\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.claude/skills/review/SKILL.md", home), "---\nname: review\ndescription: User copy\n---\nUser body\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.agents/skills/anti-slop/SKILL.md", home), "---\nname: anti-slop\ndescription: Keep UI copy plain and restrained\n---\n\nCut unmotivated chrome.\n")

	found := skill_discover_in(proj, home, "", "")
	defer skill_items_destroy(&found)
	testing.expect_value(t, len(found), 2)
	testing.expect_value(t, found[0].name, "review")
	testing.expect_value(t, found[0].desc, "Project diff review checklist") // project wins over user
	testing.expect_value(t, found[1].name, "anti-slop")

	// 4. Autocomplete picker + inline expansion at cursor preserving prefix and suffix.
	skill_test_set_cache(found[:])
	f: Text_Field
	_ = field_append_text(&f, "Before :rev after", false)
	f.cursor = len("Before :rev")
	popup: Mention_Popup_State
	mention_popup_sync(&popup, field_str(&f), field_cursor(&f))
	testing.expect(t, popup.open && popup.candidate_count == 1, ":rev opens skill picker with review")
	testing.expect_value(t, mention_candidate_kind(&popup.candidates[0]), Mention_Candidate_Kind.Skill)
	testing.expect_value(t, mention_candidate_handle(&popup.candidates[0]), ":review")

	testing.expect(t, mention_popup_handle_key(&popup, &f, .Enter), "Enter expands skill body inline")
	testing.expect(t, !popup.open, "popup closes after expansion")
	want_prompt := "Before Review the staged diff for regressions and missing tests. after"
	testing.expect_value(t, field_str(&f), want_prompt)
	testing.expect_value(t, field_cursor(&f), len("Before Review the staged diff for regressions and missing tests."))
}

// ── 7. 2x Retina headless Metal PNGs for Visual PR verification ──────────────
// Run with:
//   odin test src -define:POWER_KB_PNG_OUT=/tmp/diri-power-kb-shots -define:ODIN_TEST_NAMES=diri.test_power_keyboard_png ...
POWER_KB_PNG_OUT :: #config(POWER_KB_PNG_OUT, "")

@(test)
test_power_keyboard_png :: proc(t: ^testing.T) {
	when POWER_KB_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-power-kb-png-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_mru := g_mru
	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	saved_g: [3]type_of(g_app.groups[0])
	for i in 0 ..< 3 do saved_g[i] = g_app.groups[i]
	saved_group_count := g_app.group_count
	saved_a: [5]Agent_Thread
	for i in 0 ..< 5 do saved_a[i] = g_app.agents[i]
	saved_agent_count := g_app.agent_count
	saved_has_state := g_app.client.has_state
	saved_threads := g_app.client.state.threads
	defer {
		g_mru = saved_mru
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		for i in 0 ..< 3 do g_app.groups[i] = saved_g[i]
		g_app.group_count = saved_group_count
		for i in 0 ..< 5 do g_app.agents[i] = saved_a[i]
		g_app.agent_count = saved_agent_count
		g_app.client.has_state = saved_has_state
		g_app.client.state.threads = saved_threads
		skill_test_clear_cache()
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		field_clear(&g_app.composer_field)
		mention_popup_close(&g_app.mention_popup)
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(POWER_KB_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_composer_footer = {}

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	// ── Scene 1: Ctrl+Tab MRU session switcher overlay (Dark + Light) ────────
	{
		W, H :: f32(760), f32(460)
		g_app.group_count = 3
		g_app.groups[0] = {}
		g_app.groups[0].name_len = copy(g_app.groups[0].name_buf[:], "dirijor")
		g_app.groups[1] = {}
		g_app.groups[1].name_len = copy(g_app.groups[1].name_buf[:], "payments-api")
		g_app.groups[2] = {}
		g_app.groups[2].name_len = copy(g_app.groups[2].name_buf[:], "website")

		th_list := make([dynamic]Store_Thread, 0, 5, context.temp_allocator)
		append(&th_list, Store_Thread{id = "m-1", title = "Keyboard & composer workflows", model_id = "claude-opus-5-5", running = false})
		append(&th_list, Store_Thread{id = "m-2", title = "Fix SSH reconnect race on sleep", model_id = "gpt-6.2-astra", running = true})
		append(&th_list, Store_Thread{id = "m-3", title = "Audit Metal glyph atlas packing", model_id = "gemini-3-pro", running = false})
		g_app.client.has_state = true
		g_app.client.state.threads = th_list

		g_app.agent_count = 5
		mk_row :: proc(idx: int, id, title: string, grp: int, data: Session_Data, ts: i64) {
			g_app.agents[idx] = {group = grp, data = data, sort_ts = ts}
			g_app.agents[idx].id_len = copy(g_app.agents[idx].id_buf[:], id)
			g_app.agents[idx].title_len = copy(g_app.agents[idx].title_buf[:], title)
		}
		mk_row(0, "m-1", "Keyboard & composer workflows", 0, Chat_Data{}, 500)
		mk_row(1, "m-2", "Fix SSH reconnect race on sleep", 0, Chat_Data{}, 490)
		mk_row(2, "m-3", "Audit Metal glyph atlas packing", 1, Chat_Data{}, 480)
		mk_row(3, "m-4", "zsh — cargo test --workspace", 1, Terminal_Data{}, 470)
		mk_row(4, "m-5", "Release checklist v2.0.12", 2, Note_Data{}, 460)

		for dark in ([2]bool{true, false}) {
			g_mru = {}
			mru_push(&g_mru, "m-5")
			mru_push(&g_mru, "m-4")
			mru_push(&g_mru, "m-3")
			mru_push(&g_mru, "m-2")
			mru_push(&g_mru, "m-1")
			g_app.active_agent = 0
			_ = mru_open(&g_app, 1) // highlights m-2 (second-most-recent)

			th := theme_build(.Neutral, dark, false)
			dl := Draw_List{quads = quads, cap = qcap}
			// Quiet background sheet with subtle mock chat lines so the overlay floats over realistic context.
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			sheet := Rect{16, 16, W - 32, H - 32}
			draw_rect(&dl, sheet, th.surfaces[1], 14, th.border, 1)
			draw_text_ellipsized(&dl, "Keyboard & composer workflows", sheet.x + 24, Rect{sheet.x + 24, sheet.y + 14, 340, 24}, 340, 13.5, th.text_secondary, .Medium)
			draw_rect(&dl, Rect{sheet.x + 120, sheet.y + 74, 480, 14}, th.surfaces[2], 7)
			draw_rect(&dl, Rect{sheet.x + 120, sheet.y + 100, 390, 14}, th.surfaces[2], 7)
			draw_rect(&dl, Rect{sheet.x + 120, sheet.y + 340, 480, 62}, composer_box_fill(&th, true), 16, th.border, 1)

			_ = mru_draw(&dl, &g_app, &th, W, H, LAYER_AWAY, LAYER_AWAY)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/mru-switcher-%s.png", POWER_KB_PNG_OUT, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}
		mru_cancel()
	}

	// ── Scene 2: Queued follow-up messages with hover reorder controls ───────
	{
		W, H :: f32(720), f32(280)
		spec := model_spec_by_id("claude-opus-5-5")
		live := new(Store_Thread, context.temp_allocator)
		live.id = "t-q-shot"
		live.running = true
		live.ctx_used_tokens = 38_000
		live.ctx_window_tokens = 200_000
		append(&live.queued, Queued_Message{id = "q-1", prompt = "Run Linux and Windows compilation checks"})
		append(&live.queued, Queued_Message{id = "q-2", prompt = "Verify Dark and Light screenshots for contrast"})
		append(&live.queued, Queued_Message{id = "q-3", prompt = "Draft the pull request summary with test results"})
		defer delete(live.queued)

		g_app.active_agent = -1
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, "Follow up once the current build finishes...", true)
		g_queue_motion = false

		for dark in ([2]bool{true, false}) {
			th := theme_build(.Neutral, dark, false)
			comp_w := W - 80.0
			ch := composer_desired_height(&g_app.composer_field, comp_w, false)
			comp_r := Rect{40.0, H - 22.0 - ch, comp_w, ch}
			comp := Composer_Send{busy = true, stop = true, mode = .Queue, no_steer = false}
			queue_tray_sync(&g_app, live, 500.0)

			mx, my := f32(-100), f32(-100)
			for pass in 0 ..< 2 {
				dl := Draw_List{quads = quads, cap = qcap}
				draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[1], 0)
				hit: Composer_Followup_Hit
				_ = draw_composer_queue_tray(&dl, comp_r, live.queued[:], comp, &th, mx, my, false, &hit)
				ime: [4]f32
				g_app.mouse_x, g_app.mouse_y = mx, my
				_, _, mode_r, _ := draw_ff_input_message(
					&dl, comp_r, &g_app.composer_field, "Ask anything", "Claude Opus 5.5 · High", spec.logo_id,
					true, true, false, 1.0, &th, .Default, mx, my, false, &ime,
					nil, nil, &g_app.voice, &g_app.composer_voice_hit, .Queue, len(live.queued), &hit, false,
				)
				composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, mx, my, false)
				if pass == 0 && hit.row_count >= 3 {
					// Hover middle row (index 1) right over Move up so all 3 rows and active ↑/↓ controls show.
					rr := hit.rows[1].row_r
					mx = rr.x + rr.w - 58.0
					my = rr.y + rr.h * 0.5
					continue
				}
				bg := th.surfaces[1]
				bg[3] = 1
				path := fmt.tprintf("%s/queue-reorder-%s.png", POWER_KB_PNG_OUT, dark ? "dark" : "light")
				testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
			}
		}
	}

	// ── Scene 3: Composer :skill autocomplete picker (Dark + Light) ──────────
	{
		W, H :: f32(720), f32(340)
		spec := model_spec_by_id("claude-opus-5-5")
		live := new(Store_Thread, context.temp_allocator)
		live.ctx_used_tokens = 24_000
		live.ctx_window_tokens = 200_000

		skills := [?]Local_Skill{
			{name = "code-review", desc = "Review pending changes for correctness, edge cases, and test gaps", path = "/tmp/skills/code-review/SKILL.md"},
			{name = "anti-slop", desc = "Audit UI layout, contrast, and copy for unmotivated chrome", path = "/tmp/skills/anti-slop/SKILL.md"},
			{name = "diagnosing-bugs", desc = "Systematic reproduction and root-cause isolation loop", path = "/tmp/skills/diagnosing-bugs/SKILL.md"},
			{name = "release-notes", desc = "Summarize shipped changes in plain sentence-case notes", path = "/tmp/skills/release-notes/SKILL.md"},
			{name = "perf-audit", desc = "Profile hot paths, allocations, and frame budget regressions", path = "/tmp/skills/perf-audit/SKILL.md"},
		}
		skill_test_set_cache(skills[:])

		for dark in ([2]bool{true, false}) {
			field_clear(&g_app.composer_field)
			_ = field_append_text(&g_app.composer_field, "Before pushing, run :", true)
			mention_popup_sync(&g_app.mention_popup, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
			g_app.mention_popup.selected = 0
			g_app.mention_popup.open_sp = spring_init(1.0)
			g_app.mention_popup.hover = {}
			g_app.mention_popup.hover.opacity = spring_init(1.0)

			th := theme_build(.Neutral, dark, false)
			dl := Draw_List{quads = quads, cap = qcap}
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[1], 0)
			comp_w := W - 80.0
			ch := composer_desired_height(&g_app.composer_field, comp_w, false)
			comp_r := Rect{40.0, H - 22.0 - ch, comp_w, ch}
			ime: [4]f32
			mx, my := f32(-100), f32(-100)
			g_app.mouse_x, g_app.mouse_y = mx, my
			_, _, mode_r, _ := draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Ask anything", "Claude Opus 5.5 · High", spec.logo_id,
				false, true, false, 1.0, &th, .Default, mx, my, false, &ime,
				nil, nil, &g_app.voice, &g_app.composer_voice_hit, .Queue, 0, &g_app.composer_followup_hit, false,
			)
			composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, mx, my, false)
			_, _ = draw_mention_autocomplete_popup(&dl, &g_app.mention_popup, comp_r, &th, mx, my, 1.0 / 60.0, false)

			bg := th.surfaces[1]
			bg[3] = 1
			path := fmt.tprintf("%s/skill-picker-%s.png", POWER_KB_PNG_OUT, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}
		skill_test_clear_cache()
	}
}
