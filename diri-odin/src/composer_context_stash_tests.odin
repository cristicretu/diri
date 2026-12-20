package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_rich_mentions_threads_projects_models_and_send :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	saved_active := g_app.active_agent
	saved_groups := g_app.group_count
	saved_has_state := g_app.client.has_state
	saved_threads := g_app.client.state.threads
	saved_sgroups := g_app.client.state.groups
	defer {
		g_app.active_agent = saved_active
		g_app.group_count = saved_groups
		g_app.client.has_state = saved_has_state
		g_app.client.state.threads = saved_threads
		g_app.client.state.groups = saved_sgroups
		composer_context_clear()
		field_clear(&g_app.composer_field)
		mention_popup_close(&g_app.mention_popup)
	}

	composer_context_clear()
	field_clear(&g_app.composer_field)

	// Populate test threads & projects.
	th_list := make([dynamic]Store_Thread, 0, 4, context.temp_allocator)
	append(&th_list, Store_Thread{id = "t-cur", title = "Current session", cwd = "/tmp/diri", updated_at = 300})
	append(&th_list, Store_Thread{id = "t-auth", title = "Fix auth timeout", cwd = "/tmp/diri", updated_at = 250})
	append(&th_list, Store_Thread{id = "t-arch", title = "Archived auth", cwd = "/tmp/diri", archived = true, updated_at = 260})
	append(&th_list, Store_Thread{id = "t-sql", title = "Migrate postgres index", cwd = "/tmp/api", updated_at = 200})

	g_list := make([dynamic]Store_Group, 0, 2, context.temp_allocator)
	append(&g_list, Store_Group{name = "dirijor", path = "/Users/dev/dirijor"})
	append(&g_list, Store_Group{name = "payments-api", path = "/Users/dev/payments-api"})

	g_app.client.has_state = true
	g_app.client.state.threads = th_list
	g_app.client.state.groups = g_list
	g_app.group_count = 0
	g_app.active_agent = -1

	// 1. Bare "@" lists Agents, Threads, and Projects in order; archived thread is excluded.
	st: Mention_Popup_State
	mention_popup_sync(&st, "@", 1)
	testing.expect(t, st.open && st.candidate_count > 0, "bare @ opens picker")
	has_agent, has_thread, has_proj, saw_archived := false, false, false, false
	for i in 0 ..< st.candidate_count {
		switch &c in st.candidates[i].payload {
		case Mention_Agent:   has_agent = true
		case Mention_Thread:
			has_thread = true
			if string(c.id_buf[:c.id_len]) == "t-arch" do saw_archived = true
		case Mention_Project: has_proj = true
		case Mention_File, Mention_PR, Mention_Command, Mention_Skill:
		}
	}
	testing.expect(t, has_agent, "bare @ includes agents")
	testing.expect(t, has_thread, "bare @ includes threads")
	testing.expect(t, has_proj, "bare @ includes projects")
	testing.expect(t, !saw_archived, "archived threads must be excluded")

	// 2. Fuzzy filter for a thread ("@auth") matches "Fix auth timeout".
	_ = field_append_text(&g_app.composer_field, "Compare with @auth", true)
	mention_popup_sync(&st, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
	testing.expect(t, st.open, "@auth opens picker")
	th_idx := -1
	for i in 0 ..< st.candidate_count {
		if th, ok := &st.candidates[i].payload.(Mention_Thread); ok && string(th.id_buf[:th.id_len]) == "t-auth" {
			th_idx = i
			break
		}
	}
	testing.expect(t, th_idx >= 0, "@auth finds Fix auth timeout thread")
	if th_idx >= 0 {
		testing.expect(t, mention_apply_completion(&g_app.composer_field, &st, th_idx), "apply thread mention")
	}
	testing.expect_value(t, field_str(&g_app.composer_field), "Compare with @Fix-auth-timeout ")

	// 3. Inline token parser recognizes the inserted thread chip and Backspace deletes it atomically.
	toks := make([dynamic]Mention_Token, 0, 4, context.temp_allocator)
	mention_tokens_parse(field_str(&g_app.composer_field), &toks)
	testing.expect_value(t, len(toks), 1)
	if len(toks) == 1 {
		testing.expect_value(t, toks[0].kind, Mention_Kind.Thread)
	}

	// 4. Add a project folder mention ("@pay" -> payments-api).
	_ = field_append_text(&g_app.composer_field, "in @pay", true)
	mention_popup_sync(&st, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
	proj_idx := -1
	for i in 0 ..< st.candidate_count {
		if pj, ok := &st.candidates[i].payload.(Mention_Project); ok && mention_path(pj) == "/Users/dev/payments-api" {
			proj_idx = i
			break
		}
	}
	testing.expect(t, proj_idx >= 0, "@pay finds payments-api project")
	if proj_idx >= 0 {
		testing.expect(t, mention_apply_completion(&g_app.composer_field, &st, proj_idx), "apply project mention")
	}

	// 5. Send-time serialization emits structured MCP diri_read_session reference + folder path.
	sent := composer_context_compose(field_str(&g_app.composer_field), context.temp_allocator)
	testing.expect(t, strings.contains(sent, `session_id: t-auth`), "thread session ID present")
	testing.expect(t, strings.contains(sent, `diri_read_session(session_id="t-auth")`), "on-demand MCP read hint present")
	testing.expect(t, strings.contains(sent, `path: /Users/dev/payments-api`), "project folder path present")
	testing.expect_value(t, prompt_strip_context(sent), strings.trim_right(field_str(&g_app.composer_field), " "))

	// 6. Atomic Backspace on the project token removes the whole token and prunes it from send output.
	f := &g_app.composer_field
	// Move cursor right to the end of @payments-api (before trailing space).
	if f.len > 0 && f.buf[f.len - 1] == ' ' do f.cursor = f.len - 1
	clear(&toks)
	mention_tokens_parse(field_str(f), &toks)
	testing.expect_value(t, len(toks), 2)
	testing.expect(t, mention_tokens_handle_key(f, Event{kind = .Key_Down, key = .Backspace}, toks[:]), "backspace removes whole project token")
	composer_context_prune(field_str(f))
	sent2 := composer_context_compose(field_str(f), context.temp_allocator)
	testing.expect(t, strings.contains(sent2, `t-auth`), "thread reference remains")
	testing.expect(t, !strings.contains(sent2, `/Users/dev/payments-api`), "removed project token is not sent")

	// 7. Fuzzy model matching works (e.g. "@ne" -> @Neon).
	cands: [MAX_MENTION_CANDIDATES]Mention_Candidate
	nm := mention_build_candidates("ne", cands[:])
	testing.expect(t, nm > 0 && mention_candidate_handle(&cands[0]) == "@Neon", "model matching still ranks @Neon first")
}

@(test)
test_pr_picker_detection_filtering_and_serialization :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	defer {
		pr_picker_test_clear_cache()
		composer_context_clear()
		field_clear(&g_app.composer_field)
		mention_popup_close(&g_app.mention_popup)
	}

	// 1. Trigger detection rules.
	q1, s1, ok1 := pr_query_at_cursor("#", 1)
	testing.expect(t, ok1 && q1 == "" && s1 == 0, "bare # at start triggers")

	q2, s2, ok2 := pr_query_at_cursor("review #123", 11)
	testing.expect(t, ok2 && q2 == "123" && s2 == 7, "#123 after whitespace triggers")

	_, _, ok3 := pr_query_at_cursor("foo#123", 7)
	testing.expect(t, !ok3, "mid-word # does not trigger")

	_, _, ok4 := pr_query_at_cursor("# Heading", 9)
	testing.expect(t, !ok4, "markdown heading with space after # does not trigger")

	// 2. Pure gh JSON parsing.
	sample_json := `[
		{"number":42,"title":"Add inline context chips","url":"https://github.com/cristicretu/diri/pull/42","state":"OPEN","isDraft":false,"headRefName":"odin/context-chips-stash"},
		{"number":128,"title":"Fix SSH reconnect race","url":"https://github.com/cristicretu/diri/pull/128","state":"OPEN","isDraft":true,"headRefName":"fix/ssh-reconnect"},
		{"number":420,"title":"Optimize Metal atlas","url":"https://github.com/cristicretu/diri/pull/420","state":"MERGED","isDraft":false,"headRefName":"perf/atlas"}
	]`
	prs: [8]Prt_PR
	pn := pr_picker_parse_gh_json(sample_json, prs[:])
	testing.expect_value(t, pn, 3)
	testing.expect_value(t, prs[0].number, 42)
	testing.expect_value(t, prs[1].state, Pr_State.Draft)

	// 3. Number matching ranks exact #42 ahead of prefix #420.
	cands: [8]Mention_Candidate
	n_num := pr_picker_build_candidates(prs[:pn], "42", cands[:])
	testing.expect_value(t, n_num, 2)
	testing.expect_value(t, cands[0].payload.(Mention_PR).number, 42)
	testing.expect_value(t, cands[1].payload.(Mention_PR).number, 420)

	// 4. Text matching filters by title and branch.
	n_txt := pr_picker_build_candidates(prs[:pn], "reconnect", cands[:])
	testing.expect_value(t, n_txt, 1)
	testing.expect_value(t, cands[0].payload.(Mention_PR).number, 128)

	// 5. Selecting #42 inserts inline token and expands full PR metadata on send.
	pr_picker_test_set_cache("/tmp/repo", prs[:pn])
	saved_groups := g_app.group_count
	saved_g0 := g_app.groups[0]
	saved_ng := g_app.new_chat_group
	saved_aa := g_app.active_agent
	defer {
		g_app.group_count = saved_groups
		g_app.groups[0] = saved_g0
		g_app.new_chat_group = saved_ng
		g_app.active_agent = saved_aa
	}
	g_app.active_agent = -1
	g_app.new_chat_group = 0
	g_app.group_count = max(1, g_app.group_count)
	ws_set(g_app.groups[0].path_buf[:], &g_app.groups[0].path_len, "/tmp/repo")

	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, "Please review #42", true)
	st: Mention_Popup_State
	mention_popup_sync(&st, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
	testing.expect(t, st.open && st.candidate_count >= 1, "#42 opens PR picker")
	testing.expect_value(t, mention_candidate_kind(&st.candidates[0]), Mention_Candidate_Kind.PR)
	testing.expect(t, mention_apply_completion(&g_app.composer_field, &st, 0), "apply PR chip")
	testing.expect_value(t, field_str(&g_app.composer_field), "Please review #42 ")

	toks := make([dynamic]Mention_Token, 0, 4, context.temp_allocator)
	mention_tokens_parse(field_str(&g_app.composer_field), &toks)
	testing.expect_value(t, len(toks), 1)
	if len(toks) == 1 do testing.expect_value(t, toks[0].kind, Mention_Kind.PR)

	sent := composer_context_compose(field_str(&g_app.composer_field), context.temp_allocator)
	testing.expect(t, strings.contains(sent, `PR #42 "Add inline context chips"`), "PR number and title serialized")
	testing.expect(t, strings.contains(sent, `branch: odin/context-chips-stash`), "PR branch serialized")
	testing.expect(t, strings.contains(sent, `url: https://github.com/cristicretu/diri/pull/42`), "PR URL serialized")
	testing.expect_value(t, user_bubble_body(sent), "Please review #42")
}

@(test)
test_large_paste_auto_chip_and_inline_override :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	defer {
		composer_paste_clear()
		field_clear(&g_app.composer_field)
	}
	composer_paste_clear()
	field_clear(&g_app.composer_field)

	// 1. Line & size formatting.
	testing.expect_value(t, paste_count_lines(""), 0)
	testing.expect_value(t, paste_count_lines("single line"), 1)
	testing.expect_value(t, paste_count_lines("a\nb\n"), 2)
	testing.expect_value(t, paste_count_lines("a\nb\nc"), 3)
	testing.expect_value(t, paste_format_label(48 * 1024, 912), "Pasted text · 48 KB · 912 lines")
	testing.expect_value(t, paste_format_label(32 * 1024, 1), "Pasted text · 32 KB · 1 line")
	testing.expect_value(t, paste_format_size(1_500_000), "1.4 MB")

	// 2. Threshold: < 32 KiB pastes inline; >= 32 KiB becomes a chip.
	testing.expect(t, !composer_paste_should_chip(PASTE_CHIP_THRESHOLD - 1, false), "below 32 KiB stays inline")
	testing.expect(t, composer_paste_should_chip(PASTE_CHIP_THRESHOLD, false), "at 32 KiB auto-chips")
	testing.expect(t, !composer_paste_should_chip(PASTE_CHIP_THRESHOLD, true), "⌘⇧V force_inline bypasses chip")

	small := strings.repeat("a", 1024, context.temp_allocator)
	chipped_s, ok_s := composer_paste_text(&g_app, small, false)
	testing.expect(t, ok_s && !chipped_s, "small paste goes inline")
	testing.expect_value(t, g_app.composer_field.len, 1024)
	testing.expect_value(t, g_paste_chips.n, 0)

	field_clear(&g_app.composer_field)
	// Build a 40 KiB multi-line payload.
	sb := strings.builder_make(0, 42 * 1024, context.temp_allocator)
	for i in 0 ..< 800 {
		fmt.sbprintf(&sb, "log line %04d: processing event payload ok................\n", i)
	}
	large := strings.to_string(sb)
	testing.expect(t, len(large) >= PASTE_CHIP_THRESHOLD, "fixture >= 32 KiB")

	chipped_l, ok_l := composer_paste_text(&g_app, large, false)
	testing.expect(t, ok_l && chipped_l, "large paste auto-chips")
	testing.expect_value(t, g_app.composer_field.len, 0)
	testing.expect_value(t, g_paste_chips.n, 1)
	testing.expect_value(t, g_paste_chips.chips[0].line_count, 800)

	// 3. Send payload expansion appends the full pasted text; bubble strips it cleanly.
	sent := composer_paste_compose("Analyze these logs", context.temp_allocator)
	testing.expect(t, strings.has_prefix(sent, "Analyze these logs\n\n<pasted-text "), "typed text leads")
	testing.expect(t, strings.contains(sent, large), "every byte of pasted text is in outgoing payload")
	body, labels := prompt_split_pasted(sent, context.temp_allocator)
	testing.expect_value(t, body, "Analyze these logs")
	testing.expect_value(t, len(labels), 1)
	testing.expect(t, strings.contains(labels[0], "800 lines"), "bubble caption carries line count")

	// 4. Backspace on empty composer removes the pasted chip.
	testing.expect(t, composer_paste_chips_backspace(&g_app), "backspace drops pasted chip on empty input")
	testing.expect_value(t, g_paste_chips.n, 0)

	// 5. ⌘⇧V (force_inline = true) bypasses auto-chip and pastes raw text inline.
	chipped_in, ok_in := composer_paste_text(&g_app, large, true)
	testing.expect(t, ok_in && !chipped_in, "force_inline inserts directly into editor")
	testing.expect_value(t, g_paste_chips.n, 0)
	testing.expect_value(t, g_app.composer_field.len, len(large))
}

@(test)
test_prompt_stash_save_restore_delete_persistence_and_cap :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, err := os.make_directory_temp("", "diri-stash-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "temp home created")
	if err != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)
	defer {
		prompt_stash_reset_for_tests()
		composer_quotes_clear()
		composer_paste_clear()
		composer_context_clear()
		field_clear(&g_app.composer_field)
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	prompt_stash_reset_for_tests()
	composer_quotes_clear()
	composer_paste_clear()
	composer_context_clear()
	field_clear(&g_app.composer_field)

	// Anti-slop: empty composer + empty stash -> zero footer width (never shows "(0)").
	testing.expect_value(t, prompt_stash_footer_w(&g_app), f32(0))
	testing.expect(t, !prompt_stash_save(&g_app), "empty draft cannot be stashed")

	// Compose a rich draft with text + quote + large paste chip + thread & PR context chips.
	th_tok := composer_context_attach_thread("t-42", "Fix auth timeout")
	pr_tok := composer_context_attach_pr(99, "Add stash", "feat/stash", "https://github.com/org/repo/pull/99", .Open)
	_ = field_append_text(&g_app.composer_field, fmt.tprintf("Follow up on %s and %s", th_tok, pr_tok), true)
	_ = composer_quote_add("Quoted reply line", "Opus", false)
	big_paste := strings.repeat("line\n", 8000, context.temp_allocator)
	_ = composer_paste_chip_add(big_paste)

	// Draft exists -> footer button shows (icon-only since stash count is 0).
	testing.expect(t, prompt_stash_footer_w(&g_app) > 0, "stash icon visible when draft has content")

	// Save stash.
	testing.expect(t, prompt_stash_save(&g_app), "stash saves rich draft")
	testing.expect_value(t, g_app.composer_field.len, 0)
	testing.expect_value(t, g_cq.n, 0)
	testing.expect_value(t, g_paste_chips.n, 0)
	testing.expect_value(t, g_ctx_chips.n, 0)
	testing.expect_value(t, prompt_stash_count(), 1)

	// Verify file persisted to scratch ~/.diri-odin/prompt-stash.json and never created state.json.
	stash_path := prompt_stash_file_path()
	testing.expect(t, os.exists(stash_path), "prompt-stash.json persisted")
	testing.expect(t, !os.exists(fmt.tprintf("%s/state.json", diri_data_dir(context.temp_allocator))), "never touches daemon state.json")

	// Simulate fresh launch: clear memory and reload from scratch HOME.
	prompt_stash_reset_for_tests()
	testing.expect_value(t, prompt_stash_count(), 1)

	// Restore entry 0 and verify text + quote + paste chip + context chips all came back!
	testing.expect(t, prompt_stash_restore(&g_app, 0), "restore stashed prompt")
	testing.expect_value(t, prompt_stash_count(), 0)
	testing.expect_value(t, composer_inline_export(&g_app, field_str(&g_app.composer_field)), "Follow up on @Fix-auth-timeout and #99\n\n> [1]\n> Quoted reply line")
	testing.expect_value(t, g_cq.n, 1)
	testing.expect_value(t, g_cq.q[0].text, "Quoted reply line")
	testing.expect_value(t, g_cq.q[0].who, "Opus")
	testing.expect_value(t, g_paste_chips.n, 1)
	testing.expect_value(t, g_paste_chips.chips[0].text, big_paste)
	testing.expect_value(t, g_ctx_chips.n, 2)
	sent := composer_context_compose(field_str(&g_app.composer_field), context.temp_allocator)
	testing.expect(t, strings.contains(sent, `diri_read_session(session_id="t-42")`), "restored thread ref serializes cleanly")
	testing.expect(t, strings.contains(sent, `PR #99 "Add stash"`), "restored PR ref serializes cleanly")

	// Delete test + cap eviction test (save STASH_CAP + 5 entries).
	field_clear(&g_app.composer_field)
	composer_quotes_clear()
	composer_paste_clear()
	composer_context_clear()
	for i in 1 ..= STASH_CAP + 5 {
		_ = field_append_text(&g_app.composer_field, fmt.tprintf("Draft #%d", i), true)
		testing.expect(t, prompt_stash_save(&g_app))
	}
	testing.expect_value(t, prompt_stash_count(), STASH_CAP)
	testing.expect_value(t, g_stash.entries[0].text, fmt.tprintf("Draft #%d", STASH_CAP + 5))
	testing.expect_value(t, g_stash.entries[STASH_CAP - 1].text, "Draft #6")

	// Delete the newest entry -> next newest becomes index 0.
	testing.expect(t, prompt_stash_delete(0), "delete newest stash")
	testing.expect_value(t, prompt_stash_count(), STASH_CAP - 1)
	testing.expect_value(t, g_stash.entries[0].text, fmt.tprintf("Draft #%d", STASH_CAP + 4))
}

// 2x Retina headless Metal screenshots for visual PR verification:
//   odin test src -define:CONTEXT_CHIPS_PNG_OUT=/tmp/diri-pr1-shots -define:ODIN_TEST_NAMES=diri.test_context_chips_stash_png ...
CONTEXT_CHIPS_PNG_OUT :: #config(CONTEXT_CHIPS_PNG_OUT, "")

@(test)
test_context_chips_stash_png :: proc(t: ^testing.T) {
	when CONTEXT_CHIPS_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-pr1-shots-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	saved_groups := g_app.group_count
	saved_has_state := g_app.client.has_state
	saved_threads := g_app.client.state.threads
	saved_sgroups := g_app.client.state.groups
	saved_ng := g_app.new_chat_group
	defer {
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		g_app.group_count = saved_groups
		g_app.client.has_state = saved_has_state
		g_app.client.state.threads = saved_threads
		g_app.client.state.groups = saved_sgroups
		g_app.new_chat_group = saved_ng
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		prompt_stash_reset_for_tests()
		pr_picker_test_clear_cache()
		field_clear(&g_app.composer_field)
		mention_popup_close(&g_app.mention_popup)
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(CONTEXT_CHIPS_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_app.active_agent = -1
	g_app.new_chat_group = 0
	g_app.group_count = 0
	g_composer_footer = {}

	live := new(Store_Thread, context.temp_allocator)
	live.ctx_used_tokens = 42_000
	live.ctx_window_tokens = 200_000
	spec := model_spec_by_id("claude-opus-5-5")

	render_scene :: proc(t: ^testing.T, w, h: f32, dark: bool, live: ^Store_Thread, spec: Model_Spec, mx, my: f32, draw_mention, draw_stash: bool, path: string) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)
		comp_w := w - 80.0
		ch := composer_desired_height(&g_app.composer_field, comp_w, false)
		comp_r := Rect{40.0, h - 22.0 - ch, comp_w, ch}
		ime: [4]f32
		g_app.mouse_x, g_app.mouse_y = mx, my
		_, _, mode_r, _ := draw_ff_input_message(
			&dl, comp_r, &g_app.composer_field, "Ask anything", "Claude Opus 5.5", spec.logo_id,
			false, true, false, 1.0, &th, .Default, mx, my, false, &ime,
			nil, nil, &g_app.voice, &g_app.composer_voice_hit,
		)
		composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, mx, my, false)
		if draw_mention {
			g_app.mention_popup.open_sp = spring_init(1.0)
			_, _ = draw_mention_autocomplete_popup(&dl, &g_app.mention_popup, comp_r, &th, mx, my, 1.0 / 60.0, false)
		}
		if draw_stash {
			g_stash.open_sp = spring_init(1.0)
			_ = prompt_stash_draw_popover(&dl, &g_app, comp_r, &th, mx, my, 1.0 / 60.0)
		}
		bg := th.surfaces[1]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	// 1. Rich @ mention picker (Agents, Threads, Projects, Files) + inline chips in composer
	{
		th_list := make([dynamic]Store_Thread, 0, 4, context.temp_allocator)
		append(&th_list, Store_Thread{id = "t-auth", title = "Fix auth timeout on reconnect", cwd = "/Users/dev/dirijor", updated_at = 300})
		append(&th_list, Store_Thread{id = "t-atlas", title = "Metal glyph atlas subpixel alignment", cwd = "/Users/dev/dirijor", updated_at = 250})
		g_list := make([dynamic]Store_Group, 0, 2, context.temp_allocator)
		append(&g_list, Store_Group{name = "dirijor", path = "/Users/dev/dirijor"})
		append(&g_list, Store_Group{name = "payments-api", path = "/Users/dev/payments-api"})
		g_app.client.has_state = true
		g_app.client.state.threads = th_list
		g_app.client.state.groups = g_list

		for dark in ([2]bool{true, false}) {
			composer_context_clear()
			composer_paste_clear()
			composer_quotes_clear()
			prompt_stash_reset_for_tests()
			field_clear(&g_app.composer_field)

			th_tok := composer_context_attach_thread("t-auth", "Fix auth timeout")
			pr_tok := composer_context_attach_project("payments-api", "/Users/dev/payments-api")
			_ = field_append_text(&g_app.composer_field, fmt.tprintf("Compare %s with %s and @", th_tok, pr_tok), true)

			// Build categorized popup: Agents + Threads + Projects + Files
			st := &g_app.mention_popup
			st^ = {}
			n := mention_build_candidates("", st.candidates[:2])
			n = mention_add_thread_candidates(&g_app, "", st.candidates[:], n)
			n = mention_add_project_candidates(&g_app, "", st.candidates[:], n)
			// Add 2 representative files so all 4 categories show cleanly in the popup
			for fp in ([]string{"src/composer_context.odin", "src/mention_picker.odin"}) {
				if n < MAX_MENTION_CANDIDATES {
					st.candidates[n] = Mention_Candidate{payload = Mention_File(mention_path_make(fp))}
					n += 1
				}
			}
			st.open = true
			st.trigger_start = g_app.composer_field.len - 1
			st.trigger_end = g_app.composer_field.len
			st.candidate_count = n
			st.selected = 2 // highlight first Thread row
			st.open_sp = spring_init(1.0)
			st.hover = {}
			st.hover.opacity = spring_init(1.0)

			path := fmt.tprintf("%s/mentions-%s.png", CONTEXT_CHIPS_PNG_OUT, dark ? "dark" : "light")
			// Layout once to capture first chip's × hit box, then render with pointer hovering it
			// so the screenshot shows BOTH the hover × replacing the icon AND an at-rest chip beside it.
			render_scene(t, 720, 480, dark, live, spec, -100, -100, true, false, path)
			if g_mt_hit_n > 0 {
				hx := g_mt_hits[0].x_r.x + g_mt_hits[0].x_r.w * 0.5
				hy := g_mt_hits[0].x_r.y + g_mt_hits[0].x_r.h * 0.5
				render_scene(t, 720, 480, dark, live, spec, hx, hy, true, false, path)
			}
		}
	}

	// 2. # PR picker in composer + inline #1290 PR chip
	{
		sample_prs := `[
			{"number":1290,"title":"Composer inline context chips, PR picker, paste chips, and stash","url":"https://github.com/cristicretu/diri/pull/1290","state":"OPEN","isDraft":false,"headRefName":"odin/context-chips-stash"},
			{"number":1288,"title":"Fix SSH reconnect race on sleeping hosts","url":"https://github.com/cristicretu/diri/pull/1288","state":"OPEN","isDraft":true,"headRefName":"fix/ssh-reconnect"},
			{"number":1284,"title":"Keyboard shortcut customizer in Settings","url":"https://github.com/cristicretu/diri/pull/1284","state":"OPEN","isDraft":false,"headRefName":"feat/keybindings"},
			{"number":1279,"title":"Optimize Metal glyph atlas packing","url":"https://github.com/cristicretu/diri/pull/1279","state":"MERGED","isDraft":false,"headRefName":"perf/glyph-atlas"}
		]`
		prs: [8]Prt_PR
		pn := pr_picker_parse_gh_json(sample_prs, prs[:])
		pr_picker_test_set_cache("/Users/dev/dirijor", prs[:pn])
		g_app.group_count = 1
		ws_set(g_app.groups[0].path_buf[:], &g_app.groups[0].path_len, "/Users/dev/dirijor")

		for dark in ([2]bool{true, false}) {
			composer_context_clear()
			composer_paste_clear()
			composer_quotes_clear()
			prompt_stash_reset_for_tests()
			field_clear(&g_app.composer_field)

			_ = composer_context_attach_pr(1290, "Composer inline context chips", "odin/context-chips-stash", "https://github.com/cristicretu/diri/pull/1290", .Open)
			_ = field_append_text(&g_app.composer_field, "Check #1290 against #12", true)
			mention_popup_sync(&g_app.mention_popup, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
			g_app.mention_popup.selected = 1
			g_app.mention_popup.open_sp = spring_init(1.0)
			g_app.mention_popup.hover = {}
			g_app.mention_popup.hover.opacity = spring_init(1.0)

			path := fmt.tprintf("%s/pr-picker-%s.png", CONTEXT_CHIPS_PNG_OUT, dark ? "dark" : "light")
			render_scene(t, 720, 300, dark, live, spec, -100, -100, true, false, path)
		}
		g_app.group_count = 0
	}

	// 3. Large paste auto-chip (32 KiB+) with expanded collapsible preview
	{
		sb := strings.builder_make(0, 50 * 1024, context.temp_allocator)
		lines_head := []string{
			"2026-12-14T13:41:02Z INFO  daemon: accepted client connection fd=18",
			"2026-12-14T13:41:02Z INFO  runner: spawning claude turn thread=t-auth cwd=/Users/dev/dirijor",
			"2026-12-14T13:41:04Z WARN  mcp: diri_read_session latency=148ms session_id=t-auth",
			"2026-12-14T13:41:06Z ERROR transport: remote helper EOF after 4210ms (epoch=3)",
			"2026-12-14T13:41:06Z INFO  transport: reconnecting holder socket ~/.cache/diri/h-91a.sock",
			"2026-12-14T13:41:07Z INFO  transport: resynced snapshot seq=4182 rows=48 cols=160",
			"2026-12-14T13:41:08Z WARN  pty: output queue high-water mark reached (8192 bytes)",
		}
		for l in lines_head {
			strings.write_string(&sb, l)
			strings.write_byte(&sb, '\n')
		}
		for i in len(lines_head) ..< 912 {
			fmt.sbprintf(&sb, "2026-12-14T13:41:%02dZ DEBUG trace: frame=%04d payload=ok delta_ms=12\n", i % 60, i)
		}
		big1 := strings.to_string(sb)
		big2 := strings.repeat("metric_sample host=mac-studio rss_mb=142 cpu=3.1%\n", 1240, context.temp_allocator)

		for dark in ([2]bool{true, false}) {
			composer_context_clear()
			composer_paste_clear()
			composer_quotes_clear()
			prompt_stash_reset_for_tests()
			mention_popup_close(&g_app.mention_popup)
			field_clear(&g_app.composer_field)

			_ = composer_paste_chip_add(big1)
			_ = composer_paste_chip_add(big2)
			g_paste_chips.open1 = 1 // show expanded preview for chip 1
			_ = field_append_text(&g_app.composer_field, "Find why the remote helper dropped right before seq=4182.", true)

			path := fmt.tprintf("%s/large-paste-%s.png", CONTEXT_CHIPS_PNG_OUT, dark ? "dark" : "light")
			render_scene(t, 720, 320, dark, live, spec, -100, -100, false, false, path)
		}
	}

	// 4. Prompt stash footer control + compact popover
	{
		for dark in ([2]bool{true, false}) {
			_ = os.remove(prompt_stash_file_path())
			composer_context_clear()
			composer_paste_clear()
			composer_quotes_clear()
			prompt_stash_reset_for_tests()
			mention_popup_close(&g_app.mention_popup)
			field_clear(&g_app.composer_field)

			// Seed 3 stashed prompts
			_ = field_append_text(&g_app.composer_field, "Audit SQLite WAL checkpoint cadence under heavy writes", true)
			_ = prompt_stash_save(&g_app)

			_ = field_append_text(&g_app.composer_field, "Compare latency numbers from the last two runs", true)
			_ = composer_quote_add("p90 dropped from 83 ms to 29 ms after batching", "Opus", false)
			_ = prompt_stash_save(&g_app)

			_ = field_append_text(&g_app.composer_field, "Debug the crash log from staging", true)
			_ = composer_paste_chip_add(strings.repeat("stack frame\n", 3000, context.temp_allocator))
			_ = prompt_stash_save(&g_app)

			// Active draft + open popover
			_ = field_append_text(&g_app.composer_field, "Refactor worktree cleanup sweep to skip pinned branches", true)
			g_stash.open = true
			g_stash.selected = 0
			g_stash.open_sp = spring_init(1.0)
			g_stash.hover = {}
			g_stash.hover.opacity = spring_init(1.0)

			// First pass populates btn_r so popover anchors horizontally to the stash button.
			path := fmt.tprintf("%s/prompt-stash-%s.png", CONTEXT_CHIPS_PNG_OUT, dark ? "dark" : "light")
			render_scene(t, 720, 320, dark, live, spec, -100, -100, false, true, path)
			g_stash.hover = {}
			g_stash.hover.opacity = spring_init(1.0)
			render_scene(t, 720, 320, dark, live, spec, -100, -100, false, true, path)
		}
	}
}
