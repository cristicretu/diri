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
		c := &st.candidates[i]
		#partial switch c.kind {
		case .Agent:   has_agent = true
		case .Thread:
			has_thread = true
			if string(c.id_buf[:c.id_len]) == "t-arch" do saw_archived = true
		case .Project: has_proj = true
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
		if st.candidates[i].kind == .Thread && string(st.candidates[i].id_buf[:st.candidates[i].id_len]) == "t-auth" {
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
		if st.candidates[i].kind == .Project && string(st.candidates[i].path_buf[:st.candidates[i].path_len]) == "/Users/dev/payments-api" {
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
	testing.expect_value(t, prt_pr_state(&prs[1]), "DRAFT")

	// 3. Number matching ranks exact #42 ahead of prefix #420.
	cands: [8]Mention_Candidate
	n_num := pr_picker_build_candidates(prs[:pn], "42", cands[:])
	testing.expect_value(t, n_num, 2)
	testing.expect_value(t, cands[0].pr_number, 42)
	testing.expect_value(t, cands[1].pr_number, 420)

	// 4. Text matching filters by title and branch.
	n_txt := pr_picker_build_candidates(prs[:pn], "reconnect", cands[:])
	testing.expect_value(t, n_txt, 1)
	testing.expect_value(t, cands[0].pr_number, 128)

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
	testing.expect_value(t, st.candidates[0].kind, Mention_Candidate_Kind.PR)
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
	pr_tok := composer_context_attach_pr(99, "Add stash", "feat/stash", "https://github.com/org/repo/pull/99", "OPEN")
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
	testing.expect_value(t, field_str(&g_app.composer_field), "Follow up on @Fix-auth-timeout and #99")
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
