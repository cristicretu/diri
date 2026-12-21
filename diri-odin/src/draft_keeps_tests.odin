package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Whatever takes a draft out of the message box brings all of it back: one of everything the box can
// hold goes through each way there is. Something new the box can hold belongs in dk_fill and dk_check.

@(private = "file")
DK_SECRET :: "sk-test-0123456789abcdefghijklmn"
@(private = "file")
DK_TEXT :: "compare #42 with [Image 1]\n\n> [2]\n> picked words\n\ntoday"

@(private = "file")
Dk :: struct {
	saved:      ^App_State,
	peer:       i32,
	home, dir:  string,
	data_dir:   string,
	old_home:   string,
	img, other: string,
}

@(private = "file")
dk_begin :: proc(t: ^testing.T) -> (k: Dk) {
	test_app_wide_lock()
	k.dir, _ = os.make_directory_temp("", "diri-draft-keeps-*", context.temp_allocator)
	k.old_home = test_home_save()
	os.set_env("HOME", k.dir)
	k.data_dir = g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", k.dir)
	k.img, k.other = fmt.tprintf("%s/shot.png", k.dir), fmt.tprintf("%s/other.png", k.dir)
	testing.expect(t, os.write_entire_file(k.img, "x") == nil && os.write_entire_file(k.other, "y") == nil)
	composer_empty(&g_app)
	prompt_stash_reset_for_tests()
	k.saved = new(App_State)
	k.saved^ = g_app
	k.saved.composer_attachments = nil
	app := &g_app
	app.thread_drafts, app.home_drafts, app.splits = {}, {}, {}
	app.client.state = {}
	app.client.has_state = true
	app.group_count, app.agent_count = 0, 2
	for id, i in ([2]string{"t-a", "t-b"}) {
		app.agents[i] = {group = -1, data = Chat_Data{}}
		app.agents[i].id_len = copy(app.agents[i].id_buf[:], id)
		append(&app.client.state.threads, Store_Thread{id = id, model_id = "claude-opus-5-5"})
	}
	app.active_agent, app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = 0, -1, -1, -1
	thread_draft_bind(app)
	k.peer = ac_connect(&app.client)
	return
}

@(private = "file")
dk_end :: proc(k: ^Dk) {
	app := &g_app
	ac_disconnect(&app.client, k.peer)
	g_msg_act.edit_mi = -1
	composer_empty(app)
	thread_drafts_destroy(app)
	prompt_stash_reset_for_tests()
	delete(app.composer_attachments)
	for &th in app.client.state.threads do delete(th.messages)
	delete(app.client.state.threads)
	g_app = k.saved^
	free(k.saved)
	g_test_data_dir = k.data_dir
	test_home_restore(k.old_home)
	os.remove_all(k.dir)
	free_all(context.temp_allocator)
	test_app_wide_unlock()
}

@(private = "file")
dk_show :: proc(i: int) {
	g_app.active_agent = i
	thread_draft_bind(&g_app)
}

@(private = "file")
dk_fill :: proc(k: ^Dk) {
	app := &g_app
	_ = composer_context_add(Context_Chip{kind = .PR, token = "#42", label = "Fix login", pr_number = 42, pr_title = "Fix login"})
	_ = field_append_text(&app.composer_field, "compare #42 with ", true)
	_ = composer_add_attachment(app, k.img)
	_ = field_append_text(&app.composer_field, " today", true)
	app.composer_field.cursor = len("compare #42 with ") + 4
	_ = composer_quote_add("picked words", "Claude", true)
	_ = composer_paste_chip_add("a pasted log")
	_, _ = composer_secret_chip_add("API_KEY", DK_SECRET)
}

@(private = "file")
dk_out :: proc() -> string {
	composer_inline_sync(&g_app)
	return composer_inline_export(&g_app, field_str(&g_app.composer_field))
}

@(private = "file")
dk_check :: proc(t: ^testing.T, k: ^Dk, secret := true, loc := #caller_location) {
	app := &g_app
	testing.expect_value(t, dk_out(), DK_TEXT, loc)
	if testing.expect_value(t, len(app.composer_attachments), 1, loc) do testing.expect_value(t, app.composer_attachments[0], k.img, loc)
	if testing.expect_value(t, g_cq.n, 1, loc) do testing.expect_value(t, g_cq.q[0].who, "Claude", loc)
	if testing.expect_value(t, g_paste_chips.n, 1, loc) do testing.expect_value(t, g_paste_chips.chips[0].text, "a pasted log", loc)
	testing.expect(t, composer_context_find_token("#42") != nil, "the pull request", loc = loc)
	if testing.expect_value(t, g_secret_chips.n, secret ? 1 : 0, loc) && secret {
		testing.expect_value(t, g_secret_chips.chips[0].value, DK_SECRET, loc)
		testing.expect_value(t, secret_chip_label(&g_secret_chips.chips[0]), "API_KEY", loc)
	}
}

@(private = "file")
dk_check_empty :: proc(t: ^testing.T, loc := #caller_location) {
	testing.expect_value(t, g_app.composer_field.len + len(g_app.composer_attachments), 0, loc)
	testing.expect_value(t, g_cq.n + g_paste_chips.n + g_ctx_chips.n + g_secret_chips.n, 0, loc)
}

@(test)
test_draft_keeps_everything :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	k := dk_begin(t)
	defer dk_end(&k)
	app := &g_app
	dk_fill(&k)
	dk_check(t, &k)

	// Another chat, and back.
	dk_show(1)
	dk_check_empty(t)
	dk_show(0)
	dk_check(t, &k)

	// Stashed; something else is written and sent; restored.
	testing.expect(t, prompt_stash_save(app))
	dk_check_empty(t)
	_ = field_append_text(&app.composer_field, "first this ", true)
	_ = composer_add_attachment(app, k.other)
	composer_empty(app)
	testing.expect(t, prompt_stash_restore(app, 0))
	dk_check(t, &k)

	// A sent message edited in its place: given up, then sent.
	st := &app.client.state.threads[0]
	append(&st.messages, Store_Message{from_user = true, text = "old"}, Store_Message{text = "done"})
	for send in ([2]bool{false, true}) {
		msg_edit_begin(app, "t-a", 0, "old", nil)
		testing.expect_value(t, dk_out(), "old")
		testing.expect_value(t, g_secret_chips.n + g_paste_chips.n + g_cq.n + len(app.composer_attachments), 0)
		_ = ac_drain(k.peer)
		if send {
			submit_prompt(app, field_str(&app.composer_field))
			sent := ac_drain(k.peer)
			testing.expect(t, strings.contains(sent, `"prompt":"old"`), sent) // and none of the draft
		} else {
			msg_edit_cancel(app)
		}
		dk_check(t, &k)
	}

	// Through the files, where a secret is never written.
	drafts := strings.clone(string(thread_drafts_serialize(&app.thread_drafts)), context.temp_allocator)
	testing.expect(t, strings.contains(drafts, "shot.png") && !strings.contains(drafts, DK_SECRET) && !strings.contains(drafts, "API_KEY"), drafts)
	dk_show(-1)
	composer_empty(app)
	thread_drafts_destroy(app)
	thread_drafts_parse(&app.thread_drafts, transmute([]u8)drafts)
	dk_show(0)
	dk_check(t, &k, secret = false)
	_, _ = composer_secret_chip_add("API_KEY", DK_SECRET)
	testing.expect(t, prompt_stash_save(app))
	file, err := os.read_entire_file_from_path(prompt_stash_file_path(), context.temp_allocator)
	testing.expect(t, err == nil && strings.contains(string(file), "shot.png") && !strings.contains(string(file), DK_SECRET), "the stash on disk")
	prompt_stash_reset_for_tests()
	testing.expect(t, prompt_stash_restore(app, 0))
	dk_check(t, &k, secret = false)
}

// A secret with no words is a draft too, of the chat it was added in and no other.
@(test)
test_draft_secret_stays_with_its_chat :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	k := dk_begin(t)
	defer dk_end(&k)
	_, _ = composer_secret_chip_add("API_KEY", DK_SECRET)
	dk_show(1)
	testing.expect_value(t, g_secret_chips.n, 0)
	testing.expect(t, thread_draft_has(&g_app, 0), "its row says there is something unsent")
	testing.expect_value(t, string(thread_drafts_serialize(&g_app.thread_drafts)), "{\"version\":1,\"drafts\":[]}\n")
	dk_show(0)
	testing.expect_value(t, g_secret_chips.n, 1)
	testing.expect(t, prompt_stash_save(&g_app), "and can be stashed")
	testing.expect_value(t, g_secret_chips.n, 0)
	testing.expect_value(t, prompt_stash_entry_preview(&g_stash.entries[0]), "API_KEY")
}

// A message sent with a secret comes back with its chip, not the block the agent reads.
@(test)
test_draft_sent_secret_is_a_chip_again :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	k := dk_begin(t)
	defer dk_end(&k)
	SENT :: "deploy it\n\n<diri-secrets>\n- API_KEY: ~/.diri-odin/secrets/api-key.secret\n</diri-secrets>"
	msg_edit_begin(&g_app, "t-a", 0, SENT, nil)
	testing.expect_value(t, field_str(&g_app.composer_field), "deploy it")
	testing.expect_value(t, g_secret_chips.n, 1)
	testing.expect_value(t, composer_secrets_compose(field_str(&g_app.composer_field)), SENT)
	msg_edit_cancel(&g_app)
	testing.expect_value(t, g_secret_chips.n, 0)
	ODD :: "why is this here?\n<diri-secrets>\nnot a list\n</diri-secrets>"
	testing.expect_value(t, composer_take_secrets(ODD), ODD)
}

@(test)
test_revert_puts_the_message_back :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	k := dk_begin(t)
	defer dk_end(&k)
	app := &g_app
	st := &app.client.state.threads[0]
	m := Store_Message{from_user = true, text = "Match [Image 1]", att_refs = ATT_REFS_LATEST}
	append(&m.attachments, k.other)
	defer delete(m.attachments)
	append(&st.messages, m, Store_Message{text = "Done."})
	dk_fill(&k)
	was := g_msg_act.git_ok
	g_msg_act.git_ok = true
	defer g_msg_act.git_ok = was
	msg_actions_run(app, .Revert, 0) // asks once
	dk_check(t, &k)
	_ = ac_drain(k.peer)
	msg_actions_run(app, .Revert, 0)
	testing.expect(t, strings.contains(ac_drain(k.peer), `"restore_files":true`))
	testing.expect_value(t, dk_out(), "Match [Image 1]")
	if testing.expect_value(t, len(app.composer_attachments), 1) do testing.expect_value(t, app.composer_attachments[0], k.other)
	// The draft that was there waits in the stash.
	composer_empty(app)
	testing.expect(t, prompt_stash_restore(app, 0))
	dk_check(t, &k)
}

@(test)
test_edit_offered_for_a_long_message :: proc(t: ^testing.T) {
	m := Store_Message{from_user = true, text = strings.repeat("line\n", 40_000, context.temp_allocator)}
	out: [8]Msg_Action
	n := msg_actions_for(&m, 0, 2, false, false, false, &out)
	has := false
	for a in out[:n] do has |= a == .Edit
	testing.expect(t, has)
}

@(test)
test_repeated_chat_names_its_pictures :: proc(t: ^testing.T) {
	atts := []string{"/x/a.png", "/x/b.png"}
	testing.expect_value(t, inline_refs_to_paths("Match [Image 2] daily", atts, ATT_REFS_LATEST), "Match /x/b.png daily\n\n/x/a.png")
	testing.expect_value(t, inline_refs_to_paths("No files [Image 1]", nil, ATT_REFS_LATEST), "No files [Image 1]")
	testing.expect_value(t, inline_refs_to_paths("Typed [Image 1]", atts[:1], 0), "Typed [Image 1]\n\n/x/a.png")
}
